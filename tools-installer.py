#!/usr/bin/env python3
"""codebox tools installer: manage the shared tools store.

One copy of each heavy tool (Blender, FreeCAD, ...) is shared by every codebox
instance. The store lives on the host and is mounted read-only into agent
containers at /opt/codebox/tools; only this installer writes to it, from a
short-lived container that mounts it read-write at the SAME path (some tools
embed their install path). Python standard library only.

Usage:
  tools-installer.py [--store DIR] [--recipes DIR[:DIR...]] [--require-recipe-checksum]
                     [--keep-default] COMMAND
    install NAME[@VERSION] [--sha256 HASH] [--max-store-size BYTES]
    list [--json]            installed tools, versions, commands, default
    recipes [--json]         available recipes
    remove NAME@VERSION
    default NAME@VERSION     point the unversioned wrappers at VERSION
    check FILE [--name NAME] [--json] [--require-recipe-checksum]
                             validate a recipe file (no network, no store)
    prune [--keep N] [--dry-run] [--json]
                             remove versions that are neither a default nor
                             among a tool's N newest others, unused Ubuntu
                             packages and stale work dirs

--recipes is a colon-separated list of directories of <name>.toml files; a
later directory overrides an earlier one by name (user recipes override the
built-in ones). Missing directories are ignored.

--require-recipe-checksum (always passed by tools-service.py for agent
requests) refuses --sha256: the checksum must come from the recipe itself.
--keep-default (also passed by the service) makes `install` leave an existing
default version alone, so agents never change which version others get.
`install` exits with status 3 when the version is already installed.
--max-store-size (passed by the service when a quota is set) refuses an install
that would make the store larger than BYTES (apparent size of its files).

`check` is stricter than loading a recipe for install: https only, templates
must render for default_version, no control characters. It vets recipes that
agents propose (tools-service.py) before the user reviews them.

Store layout:
  pkgs/<name>/<version>/   tool payload, immutable once installed
  debs/<pkg>/<version>/    Ubuntu packages unpacked with dpkg-deb -x, shared
                           between tools (':' in versions is written as %3a)
  bin/<cmd>                wrapper for the tool's default version
  bin/<cmd>@<version>      wrapper for a specific version
  index.json               installed tools (written atomically)
  .lock                    flock held for the whole of any mutating command
  .tmp-*                   work dirs; renamed into place on success

Recipe format (TOML):
  name = "blender"                 optional; must match the file name
  description = "..."              one line, shown by `recipes`
  notes = "..."                    one or two lines for the agent (how to run it)
  default_version = "5.3.1"        used when no @VERSION is given
  arch = ["x86_64"]                optional; refuse on other machines
  url = "https://.../{version}/x.tar.xz"
  format = "tar"                   tar (any compression) | zip | appimage | file
  strip_components = 1             tar/zip: drop leading path components
  file_name = "tool"               file: name of the executable in the payload
                                   (default: the URL's base name)
  debs = ["libxi6", ...]           Ubuntu packages needed from the archive;
                                   only those the image lacks are fetched
  [commands]                       command -> path inside the payload, or an
  blender = "blender"              array: path followed by fixed leading args
  freecadcmd = ["AppRun", "freecadcmd"]
  [env]                            extra variables set by the wrappers
  FOO = "{prefix}/share"
  Checksum sources (one is mandatory), tried in this order:
    --sha256 HASH on the command line
    [checksums] table: "5.3.1" = "<sha256>"
    checksum_url = "https://.../{version}.sha256"   sha256sum-style file; the
                                   line for the downloaded file name is used
    github_release = "owner/repo"  the release asset's API `digest` field;
    github_tag = "{version}"       tag template (default "{version}")
    asset = "Tool-{version}.AppImage"  asset name (default: the URL's base
                                   name); with github_release, url is optional
  Placeholders in url, checksum_url, github_tag, asset and file_name:
    {version} {major} {minor} {patch} {major_minor} {arch} (uname -m)
  Placeholders in [env] values: {prefix} (payload dir), {store},
    {deb:PKG} (root of an unpacked package used by this tool).

Wrappers set LD_LIBRARY_PATH to the tool's package library dirs (prepended),
apply [env], and exec the command with its fixed args followed by "$@".
"""

import argparse
import datetime as dt
import fcntl
import hashlib
import ipaddress
import json
import os
import platform
import pwd
import re
import shlex
import shutil
import stat
import string
import subprocess
import sys
import tarfile
import tempfile
import time
import tomllib
import urllib.error
import urllib.parse
import urllib.request
import zipfile

DEFAULT_STORE = "/opt/codebox/tools"
DEFAULT_RECIPES = "/opt/codebox/recipes/builtin:/opt/codebox/recipes/user"
INDEX_VERSION = 1
CHUNK = 1024 * 1024
USER_AGENT = "codebox-tools-installer"
NAME_RE = re.compile(r"[a-z0-9][a-z0-9._-]{0,63}")
VERSION_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+~-]{0,63}")
COMMAND_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,63}")
ENV_NAME_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
SHA256_RE = re.compile(r"[0-9a-f]{64}")
DEB_NAME_RE = re.compile(r"[a-z0-9][a-z0-9.+-]+")
FORMATS = ("tar", "zip", "appimage", "file")
ARCH_ALIASES = {"amd64": "x86_64", "arm64": "aarch64"}
RECIPE_KEYS = {
    "name", "description", "notes", "default_version", "arch", "url", "format",
    "strip_components", "file_name", "debs", "commands", "env", "checksums",
    "checksum_url", "github_release", "github_tag", "asset",
}


class Fail(Exception):
    pass


class AlreadyInstalled(Fail):
    pass


class QuotaExceeded(Fail):
    pass


def quota_message(size, quota, what):
    return (f"the shared tools store would exceed its size quota: it uses {human(size)} of "
            f"{human(quota)} and {what}; ask the user to free space on the host (`codebox tools prune`, "
            "`codebox tools remove NAME@VERSION`) or to raise TOOLS_MAX_SIZE")


def info(message):
    print(message, file=sys.stderr, flush=True)


def utc_now():
    return dt.datetime.now(dt.UTC).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def machine():
    m = platform.machine()
    return ARCH_ALIASES.get(m, m)


# ---------------------------------------------------------------- recipes


def recipe_dirs(spec):
    return [d for d in spec.split(":") if d]


def find_recipes(spec):
    found = {}
    for d in recipe_dirs(spec):
        try:
            entries = sorted(os.listdir(d))
        except (FileNotFoundError, NotADirectoryError):
            continue
        except OSError as e:
            raise Fail(f"cannot read recipe directory {d}: {e.strerror}")
        for entry in entries:
            if entry.endswith(".toml") and NAME_RE.fullmatch(entry[:-5]):
                found[entry[:-5]] = os.path.join(d, entry)
    return found


def load_recipe(path):
    stem = os.path.basename(path)[:-5]
    try:
        with open(path, "rb") as f:
            r = tomllib.load(f)
    except (OSError, tomllib.TOMLDecodeError) as e:
        raise Fail(f"invalid recipe {path}: {e}")
    return parse_recipe(r, stem, path)


def has_download(recipe):
    return "url" in recipe or "github_release" in recipe


def parse_recipe(r, name, path, name_source="the file name"):
    """Validate and normalize a parsed recipe whose name must be `name`."""

    def bad(msg):
        raise Fail(f"invalid recipe {path}: {msg}")

    unknown = set(r) - RECIPE_KEYS
    if unknown:
        bad(f"unknown key(s): {', '.join(sorted(unknown))}")
    r.setdefault("name", name)
    if r["name"] != name:
        bad(f"name {r['name']!r} does not match {name_source}")
    for key in ("description", "notes", "default_version", "url", "file_name",
                "checksum_url", "github_release", "github_tag", "asset"):
        if key in r and not isinstance(r[key], str):
            bad(f"{key} must be a string")
    r.setdefault("description", "")
    r.setdefault("notes", "")
    r.setdefault("format", "tar")
    if r["format"] not in FORMATS:
        bad(f"format must be one of {', '.join(FORMATS)}")
    sc = r.setdefault("strip_components", 0)
    if not isinstance(sc, int) or isinstance(sc, bool) or sc < 0:
        bad("strip_components must be a non-negative integer")
    if "github_release" in r and not re.fullmatch(r"[\w.-]+/[\w.-]+", r["github_release"]):
        bad("github_release must be owner/repo")
    if "github_release" in r and "url" not in r and "asset" not in r:
        bad("github_release without url needs asset")
    arch = r.get("arch", [])
    if not isinstance(arch, list) or not all(isinstance(a, str) for a in arch):
        bad("arch must be an array of strings")
    r["arch"] = [ARCH_ALIASES.get(a, a) for a in arch]
    debs = r.setdefault("debs", [])
    if not isinstance(debs, list) or not all(isinstance(d, str) and DEB_NAME_RE.fullmatch(d) for d in debs):
        bad("debs must be an array of package names")
    if not has_download(r) and not debs:
        bad("needs url or github_release (or only debs, for Ubuntu packages alone)")
    cmds = r.get("commands", {})
    if not isinstance(cmds, dict):
        bad("[commands] must be a table")
    if cmds and not has_download(r):
        bad("[commands] need a download (url or github_release) to point into")
    norm = {}
    for cmd, target in cmds.items():
        if not COMMAND_RE.fullmatch(cmd):
            bad(f"invalid command name {cmd!r}")
        if isinstance(target, str):
            target = [target]
        if (not isinstance(target, list) or not target
                or not all(isinstance(t, str) and t for t in target)):
            bad(f"command {cmd} must be a path or a non-empty array of strings")
        rel = os.path.normpath(target[0])
        if rel.startswith(("/", "..")):
            bad(f"command {cmd} must point inside the payload")
        norm[cmd] = [rel] + target[1:]
    r["commands"] = norm
    env = r.setdefault("env", {})
    if not isinstance(env, dict) or not all(
            ENV_NAME_RE.fullmatch(k) and isinstance(v, str) for k, v in env.items()):
        bad("[env] must map variable names to strings")
    if "LD_LIBRARY_PATH" in env:
        bad("[env] cannot set LD_LIBRARY_PATH (the wrapper manages it)")
    sums = r.setdefault("checksums", {})
    if not isinstance(sums, dict) or not all(
            isinstance(v, str) and SHA256_RE.fullmatch(v.lower()) for v in sums.values()):
        bad("[checksums] must map versions to sha256 hex digests")
    return r


def get_recipe(spec, name):
    recipes = find_recipes(spec)
    if name not in recipes:
        raise Fail(f"no recipe named {name!r} (run `codebox tools recipes` to list them)")
    return load_recipe(recipes[name])


def placeholders(version):
    parts = re.split(r"[.]", version)
    major = parts[0]
    minor = parts[1] if len(parts) > 1 else "0"
    patch = parts[2] if len(parts) > 2 else "0"
    return {"version": version, "major": major, "minor": minor, "patch": patch,
            "major_minor": f"{major}.{minor}", "arch": machine()}


def expand(template, values, what):
    try:
        return string.Formatter().vformat(template, (), values)
    except (KeyError, IndexError, ValueError) as e:
        raise Fail(f"bad placeholder in {what} {template!r}: {e}")


# ---------------------------------------------------------------- network


def http_open(url, headers=None):
    h = {"User-Agent": USER_AGENT}
    h.update(headers or {})
    req = urllib.request.Request(url, headers=h)
    try:
        return urllib.request.urlopen(req, timeout=60)
    except urllib.error.HTTPError as e:
        raise Fail(f"download failed: {url}: HTTP {e.code}")
    except (urllib.error.URLError, OSError) as e:
        raise Fail(f"download failed: {url}: {getattr(e, 'reason', e)}")


def http_text(url, headers=None, limit=4 << 20):
    with http_open(url, headers) as resp:
        data = resp.read(limit + 1)
    if len(data) > limit:
        raise Fail(f"unexpectedly large response from {url}")
    return data.decode("utf-8", "replace")


def github_release(repo, tag):
    headers = {"Accept": "application/vnd.github+json"}
    token = os.environ.get("GITHUB_TOKEN", "").strip()
    if token:
        headers["Authorization"] = f"Bearer {token}"
    url = f"https://api.github.com/repos/{repo}/releases/tags/{urllib.parse.quote(tag)}"
    try:
        return json.loads(http_text(url, headers))
    except json.JSONDecodeError:
        raise Fail(f"invalid response from {url}")


def human(n):
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024


def download(url, dest, expected, quota=None):
    """Stream url to dest, hashing as it goes; fail unless sha256 == expected.

    quota: (store size, max store size) - refuse a download that cannot fit."""
    info(f"Downloading {url}")
    sha = hashlib.sha256()
    done = 0
    tty = sys.stderr.isatty()
    last = 0.0
    last_pct = -10
    with http_open(url) as resp, open(dest, "wb") as out:
        try:
            total = max(0, int(resp.headers.get("Content-Length") or 0))
        except ValueError:
            total = 0
        if quota and total and quota[0] + total > quota[1]:
            raise QuotaExceeded(quota_message(quota[0], quota[1], f"the download is {human(total)}"))
        while True:
            chunk = resp.read(CHUNK)
            if not chunk:
                break
            out.write(chunk)
            sha.update(chunk)
            done += len(chunk)
            if quota and quota[0] + done > quota[1]:
                raise QuotaExceeded(quota_message(quota[0], quota[1],
                                                  f"the download passed {human(done)} and is still going"))
            now = time.monotonic()
            pct = done * 100 // total if total else -1
            if tty and now - last >= 0.2:
                shown = f"{pct:3d}% " if total else ""
                sys.stderr.write(f"\r  {shown}{human(done)}" + (f" / {human(total)}" if total else "") + "   ")
                sys.stderr.flush()
                last = now
            elif not tty and ((total and pct >= last_pct + 10) or (not total and now - last >= 10)):
                info(f"  {pct}% of {human(total)}" if total else f"  {human(done)}")
                last_pct, last = pct, now
    if tty:
        sys.stderr.write(f"\r  {human(done)} downloaded" + " " * 20 + "\n")
    if total and done != total:
        raise Fail(f"download truncated: got {done} of {total} bytes from {url}")
    got = sha.hexdigest()
    if got != expected:
        raise Fail(f"checksum mismatch for {os.path.basename(dest)}: expected {expected}, got {got}")
    info(f"  sha256 OK ({got})")
    return got


def parse_checksum_file(text, filename):
    single = []
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.fullmatch(r"SHA256 \((.+)\) = ([0-9a-fA-F]{64})", line)
        if m:
            if os.path.basename(m.group(1)) == filename:
                return m.group(2).lower()
            continue
        fields = line.split(None, 1)
        if not SHA256_RE.fullmatch(fields[0].lower()):
            continue
        if len(fields) == 1:
            single.append(fields[0].lower())
            continue
        name = fields[1].strip().lstrip("*")
        if os.path.basename(name) == filename:
            return fields[0].lower()
    if len(single) == 1:
        return single[0]
    return None


def recipe_has_checksum(recipe, version):
    """True when the recipe itself can provide a checksum for version (a recipe
    without a download only has Ubuntu packages, which apt verifies)."""
    return (not has_download(recipe) or version in recipe["checksums"] or "checksum_url" in recipe
            or "github_release" in recipe)


def no_checksum_hint(recipe, version, require_recipe):
    if require_recipe:
        return (f"the recipe must provide it ([checksums], checksum_url or github_release); ask the user "
                f"to add it, or to run `codebox tools install {recipe['name']}@{version} --sha256 HASH`")
    return "pass --sha256 HASH or add it to the recipe's [checksums] table"


def resolve_source(recipe, version, cli_sha, require_recipe=False):
    """Return (url, file name, sha256, checksum source)."""
    values = placeholders(version)
    url = expand(recipe["url"], values, "url") if "url" in recipe else None
    rel = None
    if "github_release" in recipe:
        tag = expand(recipe.get("github_tag", "{version}"), values, "github_tag")
        asset_name = (expand(recipe["asset"], values, "asset") if "asset" in recipe
                      else os.path.basename(urllib.parse.urlparse(url).path))
        need_api = url is None or not (cli_sha or version in recipe["checksums"] or "checksum_url" in recipe)
        if need_api:
            rel = github_release(recipe["github_release"], tag)
            asset = next((a for a in rel.get("assets", []) if a.get("name") == asset_name), None)
            if asset is None:
                raise Fail(f"release {tag} of {recipe['github_release']} has no asset {asset_name}")
            url = url or asset.get("browser_download_url")
    filename = os.path.basename(urllib.parse.urlparse(url).path)
    if not filename:
        raise Fail(f"cannot tell the file name from {url}")

    if cli_sha:
        return url, filename, cli_sha, "--sha256"
    if version in recipe["checksums"]:
        return url, filename, recipe["checksums"][version].lower(), "recipe [checksums]"
    if "checksum_url" in recipe:
        curl = expand(recipe["checksum_url"], values, "checksum_url")
        digest = parse_checksum_file(http_text(curl), filename)
        if digest:
            return url, filename, digest, curl
        raise Fail(f"no checksum for {filename} in {curl}")
    if rel is not None:
        digest = asset.get("digest") or ""
        if digest.startswith("sha256:") and SHA256_RE.fullmatch(digest[7:].lower()):
            return url, filename, digest[7:].lower(), f"GitHub release asset digest ({recipe['github_release']})"
        raise Fail(f"GitHub asset {asset_name} has no sha256 digest; "
                   + no_checksum_hint(recipe, version, require_recipe))
    raise Fail(f"no checksum available for {recipe['name']} {version}; "
               + no_checksum_hint(recipe, version, require_recipe))


# ---------------------------------------------------------------- unpacking


def strip_path(path, n):
    parts = [p for p in path.split("/") if p not in ("", ".")]
    return "/".join(parts[n:])


def extract_tar(archive, dest, strip):
    def filt(member, path):
        name = strip_path(member.name, strip)
        if not name:
            return None
        changes = {"name": name}
        if member.islnk():
            target = strip_path(member.linkname, strip)
            if not target:
                return None
            changes["linkname"] = target
        return tarfile.data_filter(member.replace(**changes, deep=False), path)

    try:
        with tarfile.open(archive, "r:*") as tar:
            tar.extractall(dest, filter=filt)
    except (tarfile.TarError, OSError, EOFError) as e:
        raise Fail(f"cannot unpack {os.path.basename(archive)}: {e}")


def extract_zip(archive, dest, strip):
    root = os.path.realpath(dest)
    try:
        with zipfile.ZipFile(archive) as z:
            for zi in z.infolist():
                name = strip_path(zi.filename, strip)
                if not name:
                    continue
                target = os.path.realpath(os.path.join(root, name))
                if not target.startswith(root + os.sep):
                    raise Fail(f"unsafe path in {os.path.basename(archive)}: {zi.filename}")
                mode = (zi.external_attr >> 16) & 0o777
                if zi.is_dir():
                    os.makedirs(target, exist_ok=True)
                    continue
                os.makedirs(os.path.dirname(target), exist_ok=True)
                with z.open(zi) as src, open(target, "wb") as out:
                    shutil.copyfileobj(src, out, CHUNK)
                if mode:
                    os.chmod(target, mode & 0o755 | 0o644)
    except (zipfile.BadZipFile, OSError) as e:
        raise Fail(f"cannot unpack {os.path.basename(archive)}: {e}")


def extract_appimage(path, work, dest):
    os.chmod(path, 0o755)
    run = os.path.join(work, "appimage-extract")
    os.mkdir(run)
    info("Extracting AppImage (--appimage-extract)")
    p = subprocess.run([path, "--appimage-extract"], cwd=run, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    root = os.path.join(run, "squashfs-root")
    if p.returncode != 0 or not os.path.isdir(root):
        raise Fail(f"--appimage-extract failed ({p.returncode}): {p.stderr.strip()[-300:]}")
    os.unlink(path)
    os.rename(root, dest)


def unpack(recipe, version, archive, work, dest):
    fmt = recipe["format"]
    info(f"Unpacking ({fmt})")
    if fmt == "appimage":
        extract_appimage(archive, work, dest)
        return
    os.mkdir(dest)
    if fmt == "tar":
        extract_tar(archive, dest, recipe["strip_components"])
    elif fmt == "zip":
        extract_zip(archive, dest, recipe["strip_components"])
    else:
        name = expand(recipe["file_name"], placeholders(version), "file_name") \
            if "file_name" in recipe else os.path.basename(archive)
        if "/" in name or name in ("", ".", ".."):
            raise Fail(f"invalid file_name {name!r}")
        target = os.path.join(dest, name)
        os.rename(archive, target)
        os.chmod(target, 0o755)
    if os.path.exists(archive):
        os.unlink(archive)


# ---------------------------------------------------------------- Ubuntu packages


def deb_dirname(version):
    return version.replace(":", "%3a")


def dpkg_installed(pkg):
    p = subprocess.run(["dpkg-query", "-W", "-f=${db:Status-Status}", pkg],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return p.returncode == 0 and p.stdout.strip() == "installed"


def apt_opts(work):
    lists = os.path.join(work, "apt", "lists")
    cache = os.path.join(work, "apt", "cache")
    os.makedirs(os.path.join(lists, "partial"))
    os.makedirs(os.path.join(cache, "archives", "partial"))
    user = pwd.getpwuid(os.getuid()).pw_name
    opts = []
    for kv in (f"Dir::State::Lists={lists}", f"Dir::Cache={cache}", "Debug::NoLocking=1",
               f"APT::Sandbox::User={user}", "APT::Install-Recommends=false",
               "APT::Get::List-Cleanup=false"):
        opts += ["-o", kv]
    return opts


def apt(opts, args, cwd=None, what="apt-get"):
    p = subprocess.run(["apt-get", "-q"] + opts + args, cwd=cwd, stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if p.returncode != 0:
        tail = " | ".join(l for l in p.stdout.strip().splitlines()[-4:])
        raise Fail(f"{what} failed: {tail}")
    return p.stdout


def resolve_debs(store, debs, work):
    """Fetch the packages the image lacks; return ({pkg: version}, {(pkg, ver): staged dir})."""
    if not debs:
        return {}, {}
    if all(dpkg_installed(d) for d in debs):
        info(f"Ubuntu packages already in the image: {' '.join(debs)}")
        return {}, {}
    info("Resolving Ubuntu packages (apt-get update into a private directory)")
    opts = apt_opts(work)
    apt(opts, ["update"], what="apt-get update")
    out = apt(opts, ["-s", "install"] + debs, what="apt-get install simulation")
    wanted = {}
    for line in out.splitlines():
        m = re.match(r"Inst (\S+) (?:\[(\S+)\] )?\((\S+) ", line)
        if not m:
            continue
        pkg, old, ver = m.group(1).split(":")[0], m.group(2), m.group(3)
        if old:
            info(f"  warning: skipping upgrade of {pkg} (image has {old}, archive {ver}); "
                 "rebuild the codebox image if the tool fails")
            continue
        wanted[pkg] = ver
    if not wanted:
        return {}, {}
    staged = {}
    need = {p: v for p, v in wanted.items()
            if not os.path.isdir(os.path.join(store, "debs", p, deb_dirname(v)))}
    info(f"  {len(wanted)} package(s) needed, {len(need)} not yet in the store")
    if need:
        dl = os.path.join(work, "debs-download")
        os.mkdir(dl)
        apt(opts, ["download"] + [f"{p}={v}" for p, v in sorted(need.items())], cwd=dl,
            what="apt-get download")
        files = os.listdir(dl)
        for pkg, ver in sorted(need.items()):
            prefix = f"{pkg}_{deb_dirname(ver)}_"
            match = [f for f in files if f.startswith(prefix) and f.endswith(".deb")]
            if len(match) != 1:
                raise Fail(f"apt-get download did not produce {pkg} {ver}")
            target = os.path.join(work, "debs", pkg, deb_dirname(ver))
            os.makedirs(target)
            p = subprocess.run(["dpkg-deb", "-x", os.path.join(dl, match[0]), target],
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            if p.returncode != 0:
                raise Fail(f"dpkg-deb -x {match[0]} failed: {p.stderr.strip()}")
            staged[(pkg, ver)] = target
        shutil.rmtree(dl)
    shutil.rmtree(os.path.join(work, "apt"), ignore_errors=True)
    return wanted, staged


def deb_lib_dirs(root):
    dirs = []
    for base in ("usr/lib", "lib"):
        top = os.path.join(root, base)
        if not os.path.isdir(top) or os.path.islink(top):
            continue
        for entry in sorted(os.listdir(top)):
            full = os.path.join(top, entry)
            if "-linux-" in entry and os.path.isdir(full) and not os.path.islink(full):
                dirs.append(os.path.join(base, entry))
        if any(".so" in e for e in os.listdir(top)):
            dirs.append(base)
    return dirs


RELINK_MARKER = ".codebox-relinked"


def deb_roots(store, debs, staged):
    """{pkg: (dir to read now, dir in the store once committed)} for a tool's packages."""
    roots = {}
    for pkg, ver in sorted(debs.items()):
        final = store.p("debs", pkg, deb_dirname(ver))
        roots[pkg] = (staged.get((pkg, ver)) or final, final)
    return roots


def relink_debs(store, debs, staged):
    """Point absolute symlinks of unpacked packages into the store.

    dpkg-deb -x keeps links such as /etc/fonts/conf.d/x.conf ->
    /usr/share/fontconfig/conf.avail/x.conf, whose targets are not in the image
    but in the same package or another one of the tool. Retarget them: relative
    within the same package, absolute (store path) into another package. Links
    whose target is in none of the tool's packages are left alone (the image may
    provide it). A marker file makes this run once per package.
    """
    roots = deb_roots(store, debs, staged)
    fixed = 0
    for pkg, (src, _final) in roots.items():
        marker = os.path.join(src, RELINK_MARKER)
        if os.path.exists(marker):
            continue
        for dirpath, dirnames, filenames in os.walk(src):
            for fname in dirnames + filenames:
                link = os.path.join(dirpath, fname)
                if not os.path.islink(link):
                    continue
                target = os.readlink(link)
                if not target.startswith("/"):
                    continue
                rel = target.lstrip("/")
                new = None
                if os.path.lexists(os.path.join(src, rel)):
                    new = os.path.relpath(os.path.join(src, rel), dirpath)
                else:
                    for other, (osrc, ofinal) in roots.items():
                        if other != pkg and os.path.lexists(os.path.join(osrc, rel)):
                            new = os.path.join(ofinal, rel)
                            break
                if new is None:
                    continue
                tmp = link + ".codebox-tmp"
                os.symlink(new, tmp)
                os.replace(tmp, link)
                fixed += 1
        with open(marker, "w") as f:
            f.write("1\n")
    return fixed


FONT_SUFFIXES = (".ttf", ".otf", ".ttc", ".otc")
SHARED_FONTS_CONF = "fonts.conf"


def xml_escape(s):
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def fontconfig_xml(body):
    return "\n".join(['<?xml version="1.0"?>',
                      '<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">',
                      "<!-- Generated by the codebox tools installer. Do not edit. -->",
                      "<fontconfig>"] + [f"  {line}" for line in body] + ["</fontconfig>"]) + "\n"


def deb_font_dirs(roots):
    return [os.path.join(final, "usr", "share", "fonts") for src, final in roots.values()
            if os.path.isdir(os.path.join(src, "usr", "share", "fonts"))]


def fontconfig_env(store, debs, staged, payload, prefix):
    """Write <payload>/.codebox/fonts.conf for a tool with commands and return
    the variables that make fontconfig use it.

    The image has no /etc/fonts, so fontconfig would find no configuration and
    no fonts. The generated file adds the font folders of the tool's packages
    (private to the tool), the fonts shared by every tool (the store's
    fonts.conf), and includes the packages' own fonts.conf when one of them
    brings it (the image's otherwise, should a future image have one)."""
    roots = deb_roots(store, debs, staged)
    conf_root = next((final for src, final in roots.values()
                      if os.path.isfile(os.path.join(src, "etc", "fonts", "fonts.conf"))), None)
    include = os.path.join(conf_root, "etc", "fonts", "fonts.conf") if conf_root else "/etc/fonts/fonts.conf"
    body = [f"<dir>{xml_escape(d)}</dir>" for d in deb_font_dirs(roots)]
    body += ['<cachedir prefix="xdg">fontconfig</cachedir>',
             f'<include ignore_missing="yes">{xml_escape(store.p(SHARED_FONTS_CONF))}</include>',
             f'<include ignore_missing="yes">{xml_escape(include)}</include>']
    confdir = os.path.join(payload, ".codebox")
    os.makedirs(confdir, exist_ok=True)
    with open(os.path.join(confdir, "fonts.conf"), "w") as f:
        f.write(fontconfig_xml(body))
    env = {"FONTCONFIG_FILE": os.path.join(prefix, ".codebox", "fonts.conf")}
    if conf_root:
        # Relative includes in fonts.conf (conf.d) resolve against FONTCONFIG_PATH
        env["FONTCONFIG_PATH"] = os.path.join(conf_root, "etc", "fonts")
    return env


def has_font_files(root):
    for _dirpath, _dirnames, filenames in os.walk(root):
        if any(f.lower().endswith(FONT_SUFFIXES) for f in filenames):
            return True
    return False


def shared_font_dirs(store, debs, staged, payload, prefix):
    """Font folders a version without commands shares with every tool: its
    packages' usr/share/fonts, and its download when it contains font files."""
    dirs = deb_font_dirs(deb_roots(store, debs, staged))
    if has_font_files(payload):
        dirs.append(prefix)
    return dirs


def write_shared_fonts(store, index):
    """Regenerate the store's fonts.conf from the default version of every
    tool without commands; each tool's own fonts.conf includes it."""
    dirs = []
    for name, tool in sorted(index["tools"].items()):
        v = tool["versions"].get(tool.get("default"))
        if v and not v["commands"]:
            dirs += [d for d in v.get("fonts", []) if d not in dirs]
    write_file_atomic(store.p(SHARED_FONTS_CONF),
                      fontconfig_xml([f"<dir>{xml_escape(d)}</dir>" for d in dirs]), 0o644)
    return dirs


# ---------------------------------------------------------------- store


class Store:
    def __init__(self, path):
        self.path = os.path.abspath(path)
        self.index_path = os.path.join(self.path, "index.json")
        self.lock_fd = None

    def p(self, *parts):
        return os.path.join(self.path, *parts)

    def lock(self, clean=True):
        try:
            os.makedirs(self.path, exist_ok=True)
            fd = os.open(self.p(".lock"), os.O_RDWR | os.O_CREAT, 0o644)
        except OSError as e:
            raise Fail(f"the store {self.path} is not writable ({e.strerror})")
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            info("Waiting for another tools command to finish...")
            fcntl.flock(fd, fcntl.LOCK_EX)
        self.lock_fd = fd
        if not clean:
            return
        for entry in os.listdir(self.path):
            if entry.startswith(".tmp-"):
                rmtree(self.p(entry))

    def size(self):
        """Apparent size of the store's files (hard links counted once)."""
        return tree_size(self.path, set(), skip=(".lock",))

    def load(self):
        try:
            with open(self.index_path, encoding="utf-8") as f:
                index = json.load(f)
        except FileNotFoundError:
            return {"version": INDEX_VERSION, "tools": {}}
        except (OSError, json.JSONDecodeError) as e:
            raise Fail(f"cannot read {self.index_path}: {e}")
        if not isinstance(index, dict) or not isinstance(index.get("tools"), dict):
            raise Fail(f"{self.index_path} is not a codebox tools index")
        return index

    def save(self, index):
        index["version"] = INDEX_VERSION
        index["updated_at"] = utc_now()
        fd, tmp = tempfile.mkstemp(dir=self.path, prefix=".tmp-index-")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(index, f, indent=2, sort_keys=True)
                f.write("\n")
                f.flush()
                os.fsync(f.fileno())
            os.chmod(tmp, 0o644)
            os.replace(tmp, self.index_path)
        except BaseException:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

    def mkwork(self):
        return tempfile.mkdtemp(dir=self.path, prefix=".tmp-")


def tree_size(path, seen, skip=()):
    """Sum st_size of every non-directory under path (or of path itself), without
    following symlinks; inodes already in `seen` are not counted again."""

    def count(st):
        if st.st_nlink > 1:
            key = (st.st_dev, st.st_ino)
            if key in seen:
                return 0
            seen.add(key)
        return st.st_size

    try:
        st = os.lstat(path)
    except OSError:
        return 0
    if not stat.S_ISDIR(st.st_mode):
        return count(st)
    total = 0
    stack = [path]
    while stack:
        d = stack.pop()
        try:
            it = os.scandir(d)
        except OSError:
            continue
        with it:
            for e in it:
                if d == path and e.name in skip:
                    continue
                try:
                    st = e.stat(follow_symlinks=False)
                except OSError:
                    continue
                if stat.S_ISDIR(st.st_mode):
                    stack.append(e.path)
                else:
                    total += count(st)
    return total


def rmtree(path):
    def onexc(func, p, exc):
        try:
            os.chmod(os.path.dirname(p), 0o755)
            if os.path.isdir(p) and not os.path.islink(p):
                os.chmod(p, 0o755)
            func(p)
        except OSError:
            pass
    if os.path.lexists(path):
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path, onexc=onexc)
        else:
            os.unlink(path)


def owner_of_command(index, cmd, exclude=None):
    for name, tool in index["tools"].items():
        if name == exclude:
            continue
        for v in tool["versions"].values():
            if cmd in v["commands"]:
                return name
    return None


def wrapper_text(store, name, version, entry):
    prefix = store.p("pkgs", name, version)
    cmd_path, args = entry["argv"][0], entry["argv"][1:]
    lines = [
        "#!/bin/sh",
        f"# Generated by the codebox tools installer for {name} {version}. Do not edit.",
    ]
    if entry["ld_library_path"]:
        joined = ":".join(entry["ld_library_path"])
        lines.append(f"LD_LIBRARY_PATH={shlex.quote(joined)}\"${{LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}}\"")
        lines.append("export LD_LIBRARY_PATH")
    for k, v in sorted(entry["env"].items()):
        lines.append(f"{k}={shlex.quote(v)}")
        lines.append(f"export {k}")
    argv = " ".join(shlex.quote(a) for a in [os.path.join(prefix, cmd_path)] + args)
    lines.append(f'exec {argv} "$@"')
    return "\n".join(lines) + "\n"


def write_file_atomic(path, text, mode):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tmp-wrap-")
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def sync_wrappers(store, index):
    """Make bin/ match the index exactly: versioned wrappers and default wrappers."""
    bindir = store.p("bin")
    os.makedirs(bindir, exist_ok=True)
    want = {}
    for name, tool in index["tools"].items():
        for version, v in tool["versions"].items():
            for cmd, entry in v["commands"].items():
                want[f"{cmd}@{version}"] = wrapper_text(store, name, version, entry)
        d = tool.get("default")
        if d in tool["versions"]:
            for cmd, entry in tool["versions"][d]["commands"].items():
                want[cmd] = wrapper_text(store, name, d, entry)
    for fname, text in want.items():
        path = os.path.join(bindir, fname)
        try:
            with open(path) as f:
                if f.read() == text:
                    continue
        except OSError:
            pass
        write_file_atomic(path, text, 0o755)
    for fname in os.listdir(bindir):
        if fname not in want:
            rmtree(os.path.join(bindir, fname))


def unused_debs(store, index):
    """[(pkg, version dir name)] of unpacked packages no installed version uses."""
    used = set()
    for tool in index["tools"].values():
        for v in tool["versions"].values():
            for pkg, ver in v.get("debs", {}).items():
                used.add((pkg, deb_dirname(ver)))
    root = store.p("debs")
    if not os.path.isdir(root):
        return []
    return [(pkg, ver) for pkg in sorted(os.listdir(root)) if os.path.isdir(os.path.join(root, pkg))
            for ver in sorted(os.listdir(os.path.join(root, pkg))) if (pkg, ver) not in used]


def rmdir_if_empty(path):
    if os.path.isdir(path) and not os.path.islink(path) and not os.listdir(path):
        try:
            os.rmdir(path)
        except PermissionError:
            os.chmod(os.path.dirname(path), 0o755)
            os.rmdir(path)


def gc_debs(store, index):
    for pkg, ver in unused_debs(store, index):
        rmtree(store.p("debs", pkg, ver))
        rmdir_if_empty(store.p("debs", pkg))


def refresh_tool_summary(tool):
    d = tool.get("default")
    tool["commands"] = sorted(tool["versions"][d]["commands"]) if d in tool["versions"] else []


def parse_ref(ref, need_version):
    name, sep, version = ref.partition("@")
    if not NAME_RE.fullmatch(name):
        raise Fail(f"invalid tool name {name!r}")
    if sep and not VERSION_RE.fullmatch(version):
        raise Fail(f"invalid version {version!r}")
    if need_version and not version:
        raise Fail(f"specify a version: {name}@VERSION")
    return name, version or None


# ---------------------------------------------------------------- commands


def cmd_install(args):
    name, version = parse_ref(args.ref, False)
    if args.max_store_size < 0:
        raise Fail("--max-store-size must be 0 (no limit) or more")
    cli_sha = None
    if args.sha256 and args.require_recipe_checksum:
        raise Fail("--sha256 is not accepted here: the checksum must come from the recipe")
    if args.sha256:
        cli_sha = args.sha256.lower().removeprefix("sha256:")
        if not SHA256_RE.fullmatch(cli_sha):
            raise Fail("--sha256 must be 64 hex digits")
    recipe = get_recipe(args.recipes, name)
    version = version or recipe.get("default_version")
    if not version:
        raise Fail(f"recipe {name} has no default_version; use {name}@VERSION")
    if not VERSION_RE.fullmatch(version):
        raise Fail(f"invalid version {version!r}")
    if recipe["arch"] and machine() not in recipe["arch"]:
        raise Fail(f"{name} is only available for {', '.join(recipe['arch'])} (this machine is {machine()})")
    if args.require_recipe_checksum and not recipe_has_checksum(recipe, version):
        raise Fail(f"recipe {name} provides no checksum for version {version}; "
                   + no_checksum_hint(recipe, version, True))

    store = Store(args.store)
    store.lock()
    index = store.load()
    tool = index["tools"].get(name)
    if (tool and version in tool["versions"]) or os.path.lexists(store.p("pkgs", name, version)):
        raise AlreadyInstalled(f"{name} {version} is already installed"
                               + ("" if args.require_recipe_checksum
                                  else f" (remove it first with `remove {name}@{version}`)"))
    for cmd in recipe["commands"]:
        owner = owner_of_command(index, cmd, exclude=name)
        if owner:
            raise Fail(f"command {cmd} is already provided by {owner}")

    quota = None
    if args.max_store_size:
        size = store.size()
        if size > args.max_store_size:
            raise QuotaExceeded(quota_message(size, args.max_store_size, "it is already over the quota"))
        quota = (size, args.max_store_size)

    work = store.mkwork()
    committed = []
    try:
        payload = os.path.join(work, "payload")
        if has_download(recipe):
            url, filename, expected, source = resolve_source(recipe, version, cli_sha,
                                                             args.require_recipe_checksum)
            info(f"Installing {name} {version} (checksum from {source})")
            archive = os.path.join(work, "download", filename)
            os.mkdir(os.path.dirname(archive))
            digest = download(url, archive, expected, quota)
            unpack(recipe, version, archive, work, payload)
            rmtree(os.path.dirname(archive))
        else:
            if cli_sha:
                raise Fail(f"recipe {name} downloads nothing; --sha256 does not apply")
            info(f"Installing {name} {version} (Ubuntu packages only, verified by apt)")
            url = digest = None
            os.mkdir(payload)

        real_payload = os.path.realpath(payload)
        for cmd, argv in recipe["commands"].items():
            target = os.path.realpath(os.path.join(payload, argv[0]))
            if not (target + os.sep).startswith(real_payload + os.sep):
                raise Fail(f"command {cmd}: {argv[0]} points outside the payload")
            if not os.path.isfile(target) or not os.access(target, os.X_OK):
                raise Fail(f"command {cmd}: {argv[0]} is not an executable file in the payload")

        debs, staged = resolve_debs(store.path, recipe["debs"], work)
        if not has_download(recipe) and not debs:
            raise Fail(f"nothing to install: the image already has {' '.join(recipe['debs'])}")

        prefix = store.p("pkgs", name, version)
        relink_debs(store, debs, staged)
        values = {"prefix": prefix, "store": store.path}
        for pkg, ver in debs.items():
            values[f"deb:{pkg}"] = store.p("debs", pkg, deb_dirname(ver))
        env = fontconfig_env(store, debs, staged, payload, prefix) if recipe["commands"] else {}
        fonts = [] if recipe["commands"] else shared_font_dirs(store, debs, staged, payload, prefix)
        for k, v in recipe["env"].items():
            def sub(m, k=k):
                key = m.group(1)
                if key not in values:
                    raise Fail(f"bad placeholder {{{key}}} in [env] {k}"
                               + (" (not a package this tool uses)" if key.startswith("deb:") else ""))
                return values[key]
            env[k] = re.sub(r"\{([^{}]+)\}", sub, v)
        libdirs = []
        for pkg, ver in sorted(debs.items()):
            src = staged.get((pkg, ver)) or store.p("debs", pkg, deb_dirname(ver))
            dst = store.p("debs", pkg, deb_dirname(ver))
            libdirs += [os.path.join(dst, d) for d in deb_lib_dirs(src)]

        commands = {cmd: {"argv": argv, "ld_library_path": libdirs, "env": env}
                    for cmd, argv in recipe["commands"].items()}

        if quota:
            # The payload and new packages are staged inside the store, so this is
            # (almost exactly) its size once the install is committed.
            after = store.size()
            if after > quota[1]:
                raise QuotaExceeded(
                    f"installing {name} {version} would bring the shared tools store to {human(after)}, "
                    f"over its {human(quota[1])} quota (it was {human(quota[0])}); the new version was "
                    "not kept. Ask the user to free space on the host (`codebox tools prune`, "
                    "`codebox tools remove NAME@VERSION`) or to raise TOOLS_MAX_SIZE")

        # Commit: shared packages first, then the payload, then index and wrappers.
        for (pkg, ver), src in sorted(staged.items()):
            dst = store.p("debs", pkg, deb_dirname(ver))
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            os.rename(src, dst)
            committed.append(dst)
        os.makedirs(os.path.dirname(prefix), exist_ok=True)
        os.rename(payload, prefix)
        committed.append(prefix)

        tool = index["tools"].setdefault(name, {"versions": {}})
        kept_default = tool.get("default") if args.keep_default and tool.get("default") in tool["versions"] else None
        tool["description"] = recipe["description"]
        tool["notes"] = recipe["notes"]
        tool["versions"][version] = {
            "installed_at": utc_now(),
            "url": url,
            "sha256": digest,
            "commands": commands,
            "debs": dict(sorted(debs.items())),
            "recipe": find_recipes(args.recipes).get(name, ""),
        }
        if not commands:
            tool["versions"][version]["fonts"] = fonts
        tool["default"] = kept_default or version
        refresh_tool_summary(tool)
        store.save(index)
        committed = []
        sync_wrappers(store, index)
        write_shared_fonts(store, index)
    except BaseException:
        for path in reversed(committed):
            rmtree(path)
        raise
    finally:
        rmtree(work)
    if not commands:
        shared = (f"shares {len(fonts)} font folder(s) with every tool" if fonts
                  else "no commands, no fonts")
        print(f"Installed {name} {version}: {shared}"
              + (f" (the default stays {kept_default})" if kept_default else " (default)"))
    elif kept_default:
        print(f"Installed {name} {version}: {', '.join(f'{c}@{version}' for c in sorted(commands))} "
              f"(the default stays {kept_default})")
    else:
        print(f"Installed {name} {version}: {', '.join(sorted(commands))} (default)")
    if debs:
        print(f"  Ubuntu packages: {len(debs)} ({len(staged)} newly added to the store)")


def cmd_remove(args):
    name, version = parse_ref(args.ref, True)
    store = Store(args.store)
    store.lock()
    index = store.load()
    tool = index["tools"].get(name)
    if not tool or version not in tool["versions"]:
        raise Fail(f"{name} {version} is not installed")
    del tool["versions"][version]
    if not tool["versions"]:
        del index["tools"][name]
    elif tool.get("default") == version:
        tool["default"] = max(tool["versions"], key=lambda v: tool["versions"][v]["installed_at"])
        refresh_tool_summary(tool)
    store.save(index)
    sync_wrappers(store, index)
    write_shared_fonts(store, index)
    rmtree(store.p("pkgs", name, version))
    rmdir_if_empty(store.p("pkgs", name))
    gc_debs(store, index)
    msg = f"Removed {name} {version}"
    if name in index["tools"]:
        msg += f"; default is now {index['tools'][name]['default']}"
    print(msg)


def cmd_default(args):
    name, version = parse_ref(args.ref, True)
    store = Store(args.store)
    store.lock()
    index = store.load()
    tool = index["tools"].get(name)
    if not tool or version not in tool["versions"]:
        raise Fail(f"{name} {version} is not installed")
    tool["default"] = version
    refresh_tool_summary(tool)
    store.save(index)
    sync_wrappers(store, index)
    write_shared_fonts(store, index)
    print(f"{name} now defaults to {version}: {', '.join(tool['commands']) or 'no commands'}")


def cmd_repair(args):
    """Apply install-time fixes added after a version was installed: package
    symlinks pointing into the store, fontconfig settings in the wrappers, and
    the shared fonts."""
    store = Store(args.store)
    store.lock()
    index = store.load()
    links = 0
    fonts = []
    for name, tool in sorted(index["tools"].items()):
        for version, v in sorted(tool["versions"].items()):
            debs = v.get("debs") or {}
            missing = [p for p, ver in debs.items()
                       if not os.path.isdir(store.p("debs", p, deb_dirname(ver)))]
            if missing:
                info(f"  warning: {name} {version} lacks packages {' '.join(missing)}; reinstall it")
                continue
            links += relink_debs(store, debs, {})
            prefix = store.p("pkgs", name, version)
            if not os.path.isdir(prefix):
                continue
            if not v["commands"]:
                v["fonts"] = shared_font_dirs(store, debs, {}, prefix, prefix)
                continue
            os.chmod(prefix, os.stat(prefix).st_mode | stat.S_IWUSR)
            env = fontconfig_env(store, debs, {}, prefix, prefix)
            changed = False
            for entry in v["commands"].values():
                for k, val in env.items():
                    if k not in entry["env"]:
                        entry["env"][k] = val
                        changed = True
            if changed:
                fonts.append(f"{name} {version}")
    store.save(index)
    sync_wrappers(store, index)
    shared = write_shared_fonts(store, index)
    print(f"Retargeted {links} package link(s) into the store.")
    print(f"Fonts shared with every tool: {len(shared)} folder(s).")
    print(f"Added font settings to: {', '.join(fonts)}." if fonts else "No font settings were missing.")


def cmd_list(args):
    index = Store(args.store).load()
    tools = index["tools"]
    if args.json:
        out = []
        for name in sorted(tools):
            t = tools[name]
            out.append({
                "name": name,
                "default": t.get("default"),
                "description": t.get("description", ""),
                "notes": t.get("notes", ""),
                "commands": t.get("commands", []),
                "versions": [
                    {"version": v, "installed_at": e.get("installed_at"), "sha256": e.get("sha256"),
                     "commands": sorted(e.get("commands", {})), "debs": e.get("debs", {}),
                     "fonts": e.get("fonts", [])}
                    for v, e in sorted(t["versions"].items(), key=lambda kv: kv[1].get("installed_at", ""))
                ],
            })
        print(json.dumps(out, indent=2))
        return
    if not tools:
        print("No tools installed.")
        return
    for name in sorted(tools):
        t = tools[name]
        versions = sorted(t["versions"], key=lambda v: t["versions"][v].get("installed_at", ""))
        shown = ", ".join(f"{v} (default)" if v == t.get("default") else v for v in versions)
        print(f"{name}  {shown}")
        print(f"  commands: {', '.join(t.get('commands', [])) or 'none'}")
        d = t["versions"].get(t.get("default"), {})
        if d.get("fonts"):
            print("  fonts: shared with every tool")
        if t.get("notes"):
            print(f"  notes: {t['notes']}")


def cmd_recipes(args):
    recipes = find_recipes(args.recipes)
    try:
        installed = Store(args.store).load()["tools"]
    except Fail:
        installed = {}
    rows = []
    for name, path in sorted(recipes.items()):
        try:
            r = load_recipe(path)
        except Fail as e:
            info(f"warning: {e}")
            continue
        rows.append({
            "name": name,
            "description": r["description"],
            "default_version": r.get("default_version"),
            "commands": sorted(r["commands"]),
            "arch": r["arch"],
            # Versions the recipe itself can verify (what agents may install)
            "checksum_any_version": not has_download(r) or "checksum_url" in r or "github_release" in r,
            "checksum_versions": sorted(r["checksums"]),
            "path": path,
            "installed": sorted(installed.get(name, {}).get("versions", {})),
        })
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    if not rows:
        print("No recipes found.")
        return
    width = max(len(r["name"]) for r in rows)
    for r in rows:
        extra = f" [installed: {', '.join(r['installed'])}]" if r["installed"] else ""
        version = r["default_version"] or "-"
        print(f"{r['name']:<{width}}  {version:<10}  {r['description']}{extra}")


KNOWN_ARCHES = {"x86_64", "aarch64", "armv7l", "i686", "ppc64le", "s390x", "riscv64"}
# Variables that change how programs load code or find files: fine for a tool's
# own wrapper, but worth a reviewer's second look.
RISKY_ENV = {
    "PYTHONHOME", "PYTHONSTARTUP", "PYTHONUSERBASE", "NODE_OPTIONS", "PERL5OPT", "RUBYOPT",
    "BASH_ENV", "ENV", "PROMPT_COMMAND", "IFS", "HOME", "SHELL", "TMPDIR", "GIT_SSH_COMMAND",
    "GIT_CONFIG_GLOBAL", "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE", "REQUESTS_CA_BUNDLE",
    "http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "no_proxy", "NO_PROXY",
}
BIDI_CONTROLS = set("\u061c\u200e\u200f\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069")


def bad_chars(text, allow="\n\t"):
    """Name the first control or bidirectional-override character in text, or None."""
    for ch in text:
        if ch in allow:
            continue
        if ord(ch) < 0x20 or 0x7f <= ord(ch) < 0xa0 or ch in BIDI_CONTROLS:
            return f"U+{ord(ch):04X}"
    return None


def walk_strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for k, v in value.items():
            yield k
            yield from walk_strings(v)
    elif isinstance(value, list):
        for v in value:
            yield from walk_strings(v)


def https_url(url, what):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != "https":
        raise Fail(f"{what} must be an https:// URL, not {url!r}")
    if not parsed.hostname or any(c.isspace() for c in url):
        raise Fail(f"{what} is not a valid URL: {url!r}")
    if parsed.username or parsed.password:
        raise Fail(f"{what} must not contain credentials")
    return parsed


def check_recipe(path, name=None, require_checksum=False):
    """Validate a recipe file strictly, offline; return a summary for review."""
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except OSError as e:
        raise Fail(f"cannot read {path}: {e.strerror}")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise Fail("the recipe is not valid UTF-8")
    bad = bad_chars(text, "\n\t\r")
    if bad:
        raise Fail(f"the recipe contains a control character ({bad})")
    try:
        r = tomllib.loads(text)
    except tomllib.TOMLDecodeError as e:
        raise Fail(f"invalid TOML: {e}")
    for s in walk_strings(r):
        bad = bad_chars(s)
        if bad:
            raise Fail(f"a value in the recipe contains a control character ({bad})")

    if name is not None:
        source = "--name"
    elif isinstance(r.get("name"), str):
        name, source = r["name"], "its name field"
    else:
        name, source = os.path.basename(path).removesuffix(".toml"), "the file name"
    if not NAME_RE.fullmatch(name):
        raise Fail(f"invalid tool name {name!r} (from {source}): use lowercase letters, digits, '.', '_' "
                   "and '-', starting with a letter or digit, at most 64 characters")
    r = parse_recipe(r, name, path, f"the name {name!r} given by {source}")

    def invalid(msg):
        raise Fail(f"invalid recipe {path}: {msg}")

    version = r.get("default_version")
    if not version:
        invalid("needs a default_version")
    if not VERSION_RE.fullmatch(version):
        invalid(f"invalid default_version {version!r}")
    for v in r["checksums"]:
        if not VERSION_RE.fullmatch(v):
            invalid(f"invalid version {v!r} in [checksums]")
    for cmd, argv in r["commands"].items():
        if os.path.isabs(argv[0]) or ".." in argv[0].split("/"):
            invalid(f"command {cmd} must be a relative path inside the payload, without '..'")
    for k, v in r["env"].items():
        for m in re.finditer(r"\{([^{}]*)\}", v):
            key = m.group(1)
            if key not in ("prefix", "store") and not (key.startswith("deb:") and key[4:] in r["debs"]):
                invalid(f"bad placeholder {{{key}}} in [env] {k} (use {{prefix}}, {{store}} or "
                        "{deb:PKG} for a package in debs)")

    values = placeholders(version)
    rendered = {k: expand(r[k], values, k)
                for k in ("url", "checksum_url", "github_tag", "asset", "file_name") if k in r}
    tag = rendered.get("github_tag", expand("{version}", values, "github_tag"))
    warnings = []
    download = has_download(r)
    if not download:
        url = url_source = None
        purl = urllib.parse.urlsplit("")
    elif "url" in r:
        url, url_source = rendered["url"], "url"
        purl = https_url(url, "url")
    else:
        url = (f"https://github.com/{r['github_release']}/releases/download/"
               f"{urllib.parse.quote(tag)}/{urllib.parse.quote(rendered['asset'])}")
        url_source = "github_release"
        purl = urllib.parse.urlsplit(url)
    filename = os.path.basename(purl.path)
    if download and not filename:
        invalid(f"cannot tell the file name from {url}")
    asset = rendered.get("asset", filename)
    if "file_name" in rendered and ("/" in rendered["file_name"] or rendered["file_name"] in ("", ".", "..")):
        invalid(f"invalid file_name {rendered['file_name']!r}")
    if "checksum_url" in rendered:
        pcs = https_url(rendered["checksum_url"], "checksum_url")
        if pcs.hostname != purl.hostname:
            warnings.append(f"the checksum comes from a different host ({pcs.hostname}) than the download "
                            f"({purl.hostname})")

    sources = []
    if r["checksums"]:
        sources.append({"kind": "pinned", "versions": dict(sorted(r["checksums"].items()))})
    if "checksum_url" in r:
        sources.append({"kind": "checksum_url", "url": rendered["checksum_url"]})
    if "github_release" in r:
        sources.append({"kind": "github_release", "repo": r["github_release"], "tag": tag, "asset": asset})
    if not download:
        checksum = {"kind": "ubuntu-archive"}
    elif version in r["checksums"]:
        checksum = {"kind": "pinned", "sha256": r["checksums"][version].lower()}
    elif "checksum_url" in r:
        checksum = {"kind": "checksum_url", "url": rendered["checksum_url"]}
    elif "github_release" in r:
        checksum = {"kind": "github_release", "repo": r["github_release"], "tag": tag, "asset": asset}
    else:
        checksum = {"kind": "none"}
    if require_checksum and not recipe_has_checksum(r, version):
        invalid(f"no checksum source for default_version {version}: add a [checksums] entry, "
                "checksum_url or github_release")

    host = (purl.hostname or "").lower()
    github_host = host in ("github.com", "objects.githubusercontent.com") or host.endswith(".github.com")
    if download and r["checksums"] and "checksum_url" not in r and "github_release" not in r and not github_host:
        warnings.append(f"the only checksum is a hash pinned in the recipe and the download is not from "
                        f"GitHub ({host}); check the hash against the publisher's site")
    if host == "github.com" and "github_release" in r:
        parts = purl.path.strip("/").split("/")
        if len(parts) >= 2 and f"{parts[0]}/{parts[1]}".lower() != r["github_release"].lower():
            warnings.append(f"github_release {r['github_release']} is not the repository of the download URL "
                            f"({parts[0]}/{parts[1]})")
    try:
        ipaddress.ip_address(host)
        warnings.append(f"the download URL uses an IP address ({host})")
    except ValueError:
        pass
    if not download:
        ignored = sorted(k for k in ("format", "strip_components", "file_name", "checksums",
                                     "checksum_url", "github_tag", "asset")
                         if k in r and r[k] not in ("tar", 0, {}))
        if ignored:
            warnings.append(f"{', '.join(ignored)} ignored: the recipe downloads nothing")
    if not r["commands"] and r["env"]:
        warnings.append("[env] is ignored: the recipe has no commands")
    for k in sorted(r["env"]):
        if k.startswith(("LD_", "DYLD_", "GCONV")) or k.endswith("PATH") or k in RISKY_ENV:
            warnings.append(f"[env] sets {k}, which changes how programs load code or find files")
    for a in r["arch"]:
        if a not in KNOWN_ARCHES:
            warnings.append(f"unknown arch {a!r}")
    if r["arch"] and machine() not in r["arch"]:
        warnings.append(f"not installable on this machine ({machine()}): arch is {', '.join(r['arch'])}")
    if download and "file_name" in r and r["format"] != "file":
        warnings.append("file_name is ignored unless format is \"file\"")
    if download and r["strip_components"] and r["format"] not in ("tar", "zip"):
        warnings.append("strip_components is ignored unless format is \"tar\" or \"zip\"")
    if not r["description"]:
        warnings.append("no description")

    summary = {
        "name": name,
        "description": r["description"],
        "notes": r["notes"],
        "default_version": version,
        "arch": r["arch"],
        "format": r["format"],
        "strip_components": r["strip_components"],
        "url": url,
        "url_source": url_source,
        "checksum": checksum,
        "checksum_sources": sources,
        "commands": r["commands"],
        "debs": r["debs"],
        "env": r["env"],
        "warnings": warnings,
    }
    if download and r["format"] == "file":
        summary["file_name"] = rendered.get("file_name", filename)
    return summary


def cmd_check(args):
    s = check_recipe(args.file, args.name, args.require_recipe_checksum or args.check_require)
    if args.json:
        print(json.dumps(s, indent=2))
        return
    ck = s["checksum"]
    ck_text = {"pinned": lambda: f"pinned sha256 {ck['sha256']}",
               "checksum_url": lambda: f"checksum file {ck['url']}",
               "github_release": lambda: f"GitHub release digest ({ck['repo']}, tag {ck['tag']}, "
                                         f"asset {ck['asset']})",
               "ubuntu-archive": lambda: "Ubuntu archive signatures (apt)",
               "none": lambda: "none (install needs --sha256)"}[ck["kind"]]()
    print(f"Recipe {s['name']} is valid.")
    print(f"  description: {s['description']}")
    if s["notes"]:
        print(f"  notes:       {s['notes']}")
    print(f"  version:     {s['default_version']}" + (f" ({', '.join(s['arch'])})" if s["arch"] else ""))
    print(f"  download:    {s['url']} ({s['format']})" if s["url"] else "  download:    none (Ubuntu packages only)")
    print(f"  checksum:    {ck_text}")
    for cmd, argv in s["commands"].items():
        print(f"  command:     {cmd} -> {' '.join(shlex.quote(a) for a in argv)}")
    if not s["commands"]:
        print("  commands:    none (content only; fonts in it are shared with every tool)")
    if s["debs"]:
        print(f"  debs:        {' '.join(s['debs'])}")
    for k, v in s["env"].items():
        print(f"  env:         {k}={v}")
    for w in s["warnings"]:
        print(f"  warning:     {w}")


def cmd_prune(args):
    if args.keep < 0:
        raise Fail("--keep must be 0 or more")
    store = Store(args.store)
    # Keep young .tmp-* entries: report only what is clearly stale.
    store.lock(clean=False)
    index = store.load()
    kept = json.loads(json.dumps(index))
    seen = set()
    versions = []
    for name, tool in sorted(kept["tools"].items()):
        d = tool.get("default")
        others = sorted((v for v in tool["versions"] if v != d),
                        key=lambda v: tool["versions"][v].get("installed_at", ""), reverse=True)
        for v in others[args.keep:]:
            del tool["versions"][v]
            versions.append({"name": name, "version": v,
                             "bytes": tree_size(store.p("pkgs", name, v), seen)})
        if not tool["versions"]:
            del kept["tools"][name]
        elif d not in tool["versions"]:
            tool["default"] = max(tool["versions"], key=lambda v: tool["versions"][v].get("installed_at", ""))
            refresh_tool_summary(tool)
    # Payload dirs no index entry knows about (left by an interrupted run)
    orphans = []
    pkgs = store.p("pkgs")
    if os.path.isdir(pkgs):
        for name in sorted(os.listdir(pkgs)):
            if not os.path.isdir(os.path.join(pkgs, name)):
                continue
            for v in sorted(os.listdir(os.path.join(pkgs, name))):
                if v not in index["tools"].get(name, {}).get("versions", {}):
                    orphans.append({"name": name, "version": v,
                                    "bytes": tree_size(store.p("pkgs", name, v), seen)})
    debs = [{"package": pkg, "version": ver.replace("%3a", ":"), "dir": ver,
             "bytes": tree_size(store.p("debs", pkg, ver), seen)}
            for pkg, ver in unused_debs(store, kept)]
    now = time.time()
    tmps = []
    for entry in sorted(os.listdir(store.path)):
        if entry.startswith(".tmp-"):
            try:
                age = now - os.lstat(store.p(entry)).st_mtime
            except FileNotFoundError:
                continue
            if age > 3600:
                tmps.append({"path": entry, "bytes": tree_size(store.p(entry), seen)})
    freed = sum(x["bytes"] for x in versions + orphans + debs + tmps)

    if not args.dry_run:
        if versions:
            store.save(kept)
            sync_wrappers(store, kept)
            write_shared_fonts(store, kept)
        for x in versions + orphans:
            rmtree(store.p("pkgs", x["name"], x["version"]))
            rmdir_if_empty(store.p("pkgs", x["name"]))
        for x in debs:
            rmtree(store.p("debs", x["package"], x["dir"]))
            rmdir_if_empty(store.p("debs", x["package"]))
        for x in tmps:
            rmtree(store.p(x["path"]))

    if args.json:
        print(json.dumps({"dry_run": args.dry_run, "keep": args.keep, "versions": versions,
                          "orphans": orphans, "debs": [{k: v for k, v in x.items() if k != "dir"} for x in debs],
                          "tmp": tmps, "freed_bytes": freed}, indent=2))
        return
    verb = "Would remove" if args.dry_run else "Removed"
    for x in versions:
        print(f"{verb} {x['name']} {x['version']} ({human(x['bytes'])})")
    for x in orphans:
        print(f"{verb} {x['name']} {x['version']}, not in the index ({human(x['bytes'])})")
    for x in debs:
        print(f"{verb} Ubuntu package {x['package']} {x['version']} ({human(x['bytes'])})")
    for x in tmps:
        print(f"{verb} stale work dir {x['path']} ({human(x['bytes'])})")
    if not (versions or orphans or debs or tmps):
        print("Nothing to prune.")
    else:
        print(f"{'Would free' if args.dry_run else 'Freed'} {human(freed)}")


def main(argv=None):
    ap = argparse.ArgumentParser(prog="tools-installer.py",
                                 description="Manage the codebox shared tools store.")
    ap.add_argument("--store", default=DEFAULT_STORE, help=f"store directory (default {DEFAULT_STORE})")
    ap.add_argument("--recipes", default=DEFAULT_RECIPES, help="colon-separated recipe directories")
    ap.add_argument("--require-recipe-checksum", action="store_true",
                    help="refuse --sha256: only checksums provided by the recipe are accepted")
    ap.add_argument("--keep-default", action="store_true",
                    help="install: keep the tool's current default version (a first version still becomes it)")
    sub = ap.add_subparsers(dest="command", required=True, metavar="COMMAND")
    p = sub.add_parser("install", help="install NAME[@VERSION]")
    p.add_argument("ref", metavar="NAME[@VERSION]")
    p.add_argument("--sha256", metavar="HASH", help="expected sha256 of the download")
    p.add_argument("--max-store-size", type=int, default=0, metavar="BYTES",
                   help="refuse the install if the store would grow beyond BYTES (0: no limit)")
    p.set_defaults(func=cmd_install)
    p = sub.add_parser("check", help="validate a recipe file without installing anything")
    p.add_argument("file", metavar="FILE")
    p.add_argument("--name", help="tool name (default: the recipe's name, else the file name)")
    p.add_argument("--json", action="store_true", help="print a summary for review as JSON")
    p.add_argument("--require-recipe-checksum", dest="check_require", action="store_true",
                   help="the recipe must provide a checksum for its default version")
    p.set_defaults(func=cmd_check)
    p = sub.add_parser("prune", help="remove old versions, unused Ubuntu packages and stale work dirs")
    p.add_argument("--keep", type=int, default=0, metavar="N",
                   help="also keep each tool's N newest non-default versions (default 0)")
    p.add_argument("--dry-run", action="store_true", help="only show what would be removed")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_prune)
    p = sub.add_parser("repair", help="apply newer install-time fixes to installed tools")
    p.set_defaults(func=cmd_repair)
    p = sub.add_parser("list", help="list installed tools")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_list)
    p = sub.add_parser("recipes", help="list available recipes")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_recipes)
    p = sub.add_parser("remove", help="remove NAME@VERSION")
    p.add_argument("ref", metavar="NAME@VERSION")
    p.set_defaults(func=cmd_remove)
    p = sub.add_parser("default", help="make NAME@VERSION the default")
    p.add_argument("ref", metavar="NAME@VERSION")
    p.set_defaults(func=cmd_default)
    args = ap.parse_args(argv)
    os.umask(0o022)
    try:
        args.func(args)
    except Fail as e:
        if sys.stderr.isatty():
            sys.stderr.write("\n")
        print(f"Error: {e}", file=sys.stderr)
        return 3 if isinstance(e, AlreadyInstalled) else 1
    except OSError as e:
        where = f": {e.filename}" if e.filename else ""
        print(f"Error: {e.strerror or e}{where}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("Error: interrupted; the store was left unchanged", file=sys.stderr)
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())
