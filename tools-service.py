#!/usr/bin/env python3
"""codebox tools service: lets agents install catalog tools into the shared store.

Agents reach it over a unix socket (HTTP/1.1) with a per-instance bearer token
(one JSON file per instance in --tokens). It only installs recipes from the
read-only recipe directories: agents choose a recipe name and optionally a
version, never URLs, checksums or commands. The checksum must come from the
recipe (the installer runs with --require-recipe-checksum). Installed versions
are immutable and agents cannot remove tools or change defaults. Agents may
propose new recipes: those are only stored (in --proposals) for the user to
review and approve on the host; this service never installs from them. Every
request is appended to a monthly JSONL audit log. Python standard library only.

Endpoints (all but /health need "Authorization: Bearer <token>"):
  GET  /health    {"ok": true}
  GET  /recipes   installer `recipes --json`
  GET  /tools     installer `list --json`
  POST /install   {"name": "fzf", "version": "0.56.3"} (version optional);
                  streams the installer's output as text/plain lines, then
                  "CODEBOX-TOOLS-RESULT ok[ already installed]" or
                  "CODEBOX-TOOLS-RESULT error <message>"
  POST /propose   {"recipe": "<TOML>", "name": "...", "message": "..."} (name and
                  message optional): validates the recipe with installer
                  `check` and stores it in --proposals for the user to review
                  and approve on the host; 201 {"id", "name", "summary"}.
                  Proposing never installs anything.

With --max-store-size, installs that would grow the store beyond it fail.

An install runs in its own thread and finishes even if the client goes away;
a second request for the same NAME@VERSION attaches to the running install.
"""

import argparse
import datetime as dt
import hashlib
import hmac
import http.server
import importlib.util
import json
import os
import secrets
import shutil
import signal
import socket
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
import tomllib

RESULT = "CODEBOX-TOOLS-RESULT"
MAX_BODY = 4096
MAX_PROPOSE_BODY = 512 * 1024
MAX_RECIPE = 64 * 1024
MAX_MESSAGE = 500
MAX_PENDING = 20
MAX_TOKEN_FILE = 4096
QUERY_TIMEOUT = 60
INSTALL_TIMEOUT = 3 * 3600
HEARTBEAT = 30
STOP_GRACE = 8
INSTALLER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "tools-installer.py")


def fail(message):
    print(f"🛑 Error: {message}", file=sys.stderr)
    sys.exit(1)


def log(message):
    sys.stderr.write(f"{iso(utc_now())} {message}\n")
    sys.stderr.flush()


def utc_now():
    return dt.datetime.now(dt.UTC)


def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def load_installer(path):
    """The installer as a module, for its name/version rules and recipe loading."""
    sys.dont_write_bytecode = True  # no __pycache__ next to it (read-only in the image anyway)
    spec = importlib.util.spec_from_file_location("codebox_tools_installer", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Audit:
    """Append-only JSONL, one file per month: <dir>/<YYYY-MM>.jsonl."""

    def __init__(self, directory):
        self.directory = directory
        self.lock = threading.Lock()

    def path(self, now):
        return os.path.join(self.directory, now.strftime("%Y-%m") + ".jsonl")

    def check(self):
        os.makedirs(self.directory, exist_ok=True)
        os.close(os.open(self.path(utc_now()), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600))

    def write(self, **fields):
        now = utc_now()
        record = {"time": iso(now), "instance": None, "workspace": None, "action": None,
                  "name": None, "version": None, "status": None, "seconds": None, "error": None}
        record.update(fields)
        line = (json.dumps(record, separators=(",", ":")) + "\n").encode()
        try:
            with self.lock:
                fd = os.open(self.path(now), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
                try:
                    os.write(fd, line)
                finally:
                    os.close(fd)
        except OSError as e:
            log(f"audit write failed: {e}")


class Tokens:
    """Maps bearer tokens to {"instance", "workspace"} from <dir>/<key>.json.

    Re-scanned on every lookup: the directory is tiny, new instances appear at any
    time, and a stopped instance's token must stop working as soon as its file goes."""

    def __init__(self, path):
        self.path = path

    def scan(self):
        found = []
        try:
            entries = list(os.scandir(self.path))
        except OSError:
            return found
        for entry in entries:
            # Skip dot files: codebox.sh writes token files atomically via .tmp.* names.
            if entry.name.startswith(".") or not entry.name.endswith(".json"):
                continue
            if not entry.is_file(follow_symlinks=False):
                continue
            try:
                with open(entry.path, "rb") as f:
                    data = json.loads(f.read(MAX_TOKEN_FILE + 1)[:MAX_TOKEN_FILE])
            except (OSError, ValueError):
                continue
            if not isinstance(data, dict):
                continue
            token = data.get("token")
            if not isinstance(token, str) or len(token) < 16:
                continue
            found.append((token.encode(), {
                "instance": str(data.get("instance") or entry.name[:-5])[:200],
                "workspace": str(data.get("workspace") or "")[:1000] or None,
            }))
        return found

    def lookup(self, token):
        if not token:
            return None
        wanted = token.encode()
        match = None
        for secret, who in self.scan():
            # Compare against every entry (constant time each, no early exit)
            if hmac.compare_digest(secret, wanted):
                if match is not None:
                    return None  # the same token in two files is ambiguous; trust neither
                match = who
        return match


class Job:
    """One installer run for NAME@VERSION; output lines are kept for attached clients."""

    def __init__(self, name, version, who):
        self.name = name
        self.version = version
        self.who = who
        self.lines = []
        self.done = False
        self.status = None   # "ok" | "error"
        self.result = None   # text after RESULT
        self.error = None
        self.proc = None
        self.started = time.monotonic()
        self.cond = threading.Condition()

    def add(self, line):
        with self.cond:
            self.lines.append(line)
            self.cond.notify_all()

    def finish(self, status, result, error=None):
        with self.cond:
            self.status, self.result, self.error = status, result, error
            self.done = True
            self.cond.notify_all()


class Service:
    def __init__(self, cfg, installer):
        self.cfg = cfg
        self.inst = installer
        self.jobs = {}
        self.lock = threading.Lock()
        self.stopping = False
        self.active = 0
        self.idle = threading.Condition()
        self.proposals_lock = threading.Lock()

    def handler_started(self):
        with self.idle:
            self.active += 1

    def handler_finished(self):
        with self.idle:
            self.active -= 1
            self.idle.notify_all()

    def wait_handlers(self, timeout):
        """Let in-flight requests send their result and write their audit line."""
        with self.idle:
            self.idle.wait_for(lambda: self.active == 0, timeout=timeout)

    def installer_cmd(self, *args):
        return [sys.executable, "-I", "-u", self.cfg.installer, "--store", self.cfg.store,
                "--recipes", self.cfg.recipes, "--require-recipe-checksum", "--keep-default", *args]

    def installer_env(self):
        env = {"PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
               "HOME": os.environ.get("HOME", "/tmp"), "LANG": "C.UTF-8",
               "TMPDIR": os.environ.get("TMPDIR", "/tmp")}
        for var in ("GITHUB_TOKEN", "http_proxy", "https_proxy", "no_proxy",
                    "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY"):
            if os.environ.get(var, "").strip():
                env[var] = os.environ[var].strip()
        return env

    def query(self, *args):
        """Run a read-only installer command that prints JSON; return the parsed value."""
        p = subprocess.run(self.installer_cmd(*args), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, text=True, env=self.installer_env(),
                           timeout=QUERY_TIMEOUT)
        if p.returncode != 0:
            raise RuntimeError(p.stderr.strip().splitlines()[-1] if p.stderr.strip() else
                               f"installer exited with status {p.returncode}")
        return json.loads(p.stdout)

    def installed(self, name, version):
        try:
            tool = self.inst.Store(self.cfg.store).load()["tools"].get(name)
        except self.inst.Fail:
            return False
        return bool(tool and version in tool.get("versions", {}))

    def resolve(self, name, version):
        """Validate a request against the recipes; return (version, None) or (None, (code, message))."""
        recipes = self.inst.find_recipes(self.cfg.recipes)
        if name not in recipes:
            hint = ("write a recipe and submit it with `codebox-tools propose FILE`" if self.cfg.proposals
                    else "ask the user to add a recipe")
            return None, (404, f"no recipe named {name!r} (`codebox-tools recipes` lists them; {hint})")
        try:
            recipe = self.inst.load_recipe(recipes[name])
        except self.inst.Fail as e:
            return None, (500, str(e))
        version = version or recipe.get("default_version")
        if not version:
            return None, (400, f"recipe {name} has no default version; use {name}@VERSION")
        if not self.inst.VERSION_RE.fullmatch(version):
            return None, (500, f"recipe {name} has an invalid default version")
        if not self.inst.recipe_has_checksum(recipe, version):
            return None, (403, f"recipe {name} provides no checksum for version {version}, so it cannot "
                               "be installed from an agent; ask the user to add one to the recipe or to "
                               f"run `codebox tools install {name}@{version} --sha256 HASH` on the host")
        return version, None

    def get_job(self, name, version, who):
        """Return (job, attached). Starts a new installer run unless one is running."""
        key = (name, version)
        with self.lock:
            if self.stopping:
                return None, False
            job = self.jobs.get(key)
            if job is not None:
                return job, True
            job = Job(name, version, who)
            self.jobs[key] = job
        threading.Thread(target=self.run_job, args=(job,), name=f"install-{name}@{version}",
                         daemon=True).start()
        return job, False

    def run_job(self, job):
        ref = f"{job.name}@{job.version}"
        last_error = None
        args = ["install", ref]
        if self.cfg.max_store_size:
            args += ["--max-store-size", str(self.cfg.max_store_size)]
        try:
            job.proc = subprocess.Popen(
                self.installer_cmd(*args), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, env=self.installer_env(), start_new_session=True)
            killer = threading.Timer(INSTALL_TIMEOUT, self.interrupt, args=(job, signal.SIGKILL))
            killer.daemon = True
            killer.start()
            try:
                for raw in job.proc.stdout:
                    line = raw.decode("utf-8", "replace").rstrip("\r\n")
                    # Progress lines on a tty use \r; keep only the last segment
                    line = line.rsplit("\r", 1)[-1]
                    if line.startswith("Error: "):
                        last_error = line[len("Error: "):]
                    job.add(line)
                rc = job.proc.wait()
            finally:
                killer.cancel()
        except Exception as e:
            log(f"install {ref} failed to run: {e!r}")
            job.finish("error", f"error the installer could not run: {e}", str(e))
            return
        finally:
            with self.lock:
                self.jobs.pop((job.name, job.version), None)
        if rc == 0:
            job.finish("ok", "ok")
        elif rc == 3:
            job.finish("ok", "ok already installed")
        else:
            if self.stopping:
                msg = "the tools service was stopped during the install (the store was left unchanged)"
            elif rc < 0:
                msg = f"installer killed by signal {-rc}"
            else:
                msg = last_error or f"installer exited with status {rc}"
            job.finish("error", f"error {msg}", msg)

    def check_recipe(self, recipe, name):
        """Run installer `check` on the recipe text; return (summary, None) or (None, error)."""
        with tempfile.TemporaryDirectory(prefix="codebox-propose-") as tmp:
            path = os.path.join(tmp, "proposal.toml")
            with open(path, "w", encoding="utf-8") as f:
                f.write(recipe)
            args = ["check", path, "--json", "--require-recipe-checksum"]
            if name:
                args += ["--name", name]
            try:
                return self.query(*args), None
            except subprocess.TimeoutExpired:
                return None, "checking the recipe timed out"
            except ValueError:
                return None, "the installer returned an invalid summary"
            except RuntimeError as e:
                msg = str(e).removeprefix("Error: ").replace(f"invalid recipe {path}: ", "")
                msg = msg.replace(path, "the recipe")
                return None, msg

    def pending(self, instance):
        """Number of proposals from this instance still waiting for the user."""
        count = 0
        try:
            entries = list(os.scandir(self.cfg.proposals))
        except OSError:
            return 0
        for entry in entries:
            if entry.name.startswith(".") or not entry.is_dir(follow_symlinks=False):
                continue
            try:
                with open(os.path.join(entry.path, "meta.json"), encoding="utf-8") as f:
                    meta = json.load(f)
            except (OSError, ValueError):
                continue
            if isinstance(meta, dict) and meta.get("instance") == instance:
                count += 1
        return count

    def store_proposal(self, recipe_bytes, summary, who, message):
        """Write <proposals>/<id>/{recipe.toml,meta.json} atomically; return the id."""
        base = self.cfg.proposals
        tmp = tempfile.mkdtemp(prefix=".tmp-", dir=base)
        try:
            os.chmod(tmp, 0o700)
            now = utc_now()
            meta = {"id": None, "name": summary["name"], "instance": who["instance"],
                    "workspace": who["workspace"], "time": iso(now),
                    "sha256": hashlib.sha256(recipe_bytes).hexdigest()}
            if message:
                meta["message"] = message
            meta["summary"] = summary
            for _ in range(10):
                pid = f"{now.strftime('%Y%m%dT%H%M%SZ')}-{secrets.token_hex(3)}"
                if not os.path.lexists(os.path.join(base, pid)):
                    break
            else:
                raise RuntimeError("could not pick a free proposal id")
            meta["id"] = pid
            for fname, data in (("recipe.toml", recipe_bytes),
                                ("meta.json", (json.dumps(meta, indent=2) + "\n").encode())):
                fd = os.open(os.path.join(tmp, fname), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(fd, "wb") as f:
                    f.write(data)
                    f.flush()
                    os.fsync(f.fileno())
            os.rename(tmp, os.path.join(base, pid))
            return pid
        except BaseException:
            shutil.rmtree(tmp, ignore_errors=True)
            raise

    def interrupt(self, job, sig):
        proc = job.proc
        if proc is None or proc.poll() is not None:
            return
        try:
            os.killpg(proc.pid, sig)
        except (ProcessLookupError, PermissionError):
            pass

    def shutdown(self):
        """Interrupt running installs; SIGINT lets the installer roll back its work dir."""
        with self.lock:
            self.stopping = True
            jobs = list(self.jobs.values())
        for job in jobs:
            log(f"interrupting install of {job.name}@{job.version}")
            self.interrupt(job, signal.SIGINT)
        deadline = time.monotonic() + STOP_GRACE
        for job in jobs:
            with job.cond:
                job.cond.wait_for(lambda: job.done, timeout=max(0, deadline - time.monotonic()))
            if not job.done:
                self.interrupt(job, signal.SIGKILL)
                with job.cond:
                    job.cond.wait_for(lambda: job.done, timeout=2)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "codebox-tools"
    sys_version = ""
    timeout = 60

    def address_string(self):
        return "unix"

    def log_request(self, code="-", size="-"):
        pass

    def log_message(self, format, *args):
        log(f"{format % args}")

    def do_GET(self):
        self._dispatch()

    do_PUT = do_POST = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = do_GET

    def send_error(self, code, message=None, explain=None):
        # Only reached for errors raised by BaseHTTPRequestHandler itself.
        self.close_connection = True
        message = message or self.responses.get(code, ("error",))[0]
        try:
            self._json(code, {"error": message})
        except OSError:
            pass
        AUDIT.write(action="error", status="error", error=f"HTTP {code}: {message}")

    def _dispatch(self):
        self.t0 = time.monotonic()
        self.who = None
        self.rec = {"action": "error", "status": "error"}
        self._sent = False
        path = self.path.partition("?")[0]
        if path == "/health":
            if self.command == "GET":
                self._json(200, {"ok": True})
            else:
                self._error(405, "method not allowed", allow="GET")
            return
        routes = {"/recipes": "GET", "/tools": "GET", "/install": "POST", "/propose": "POST"}
        SERVICE.handler_started()
        try:
            if path not in routes:
                self.rec["error"] = f"{self.command} {path[:100]}: not found"
                self.close_connection = True
                return self._error(404, "not found")
            if self.command != routes[path]:
                self.rec["error"] = f"{self.command} {path}: method not allowed"
                self.close_connection = True
                return self._error(405, "method not allowed", allow=routes[path])
            self.who = self._authenticate()
            if self.who is None:
                self.rec.update(action=path[1:], status="denied", error="missing or unknown token")
                self.close_connection = True
                return self._error(401, "missing or unknown token")
            if path == "/install":
                return self._install()
            if path == "/propose":
                return self._propose()
            self.rec["action"] = path[1:]
            try:
                data = SERVICE.query("recipes" if path == "/recipes" else "list", "--json")
            except (RuntimeError, ValueError, subprocess.TimeoutExpired) as e:
                self.rec["error"] = str(e)
                return self._error(500, str(e))
            self.rec["status"] = "ok"
            self._json(200, data)
        except (ConnectionError, TimeoutError):
            self.close_connection = True
            self.rec.setdefault("error", "client disconnected")
        except Exception as e:
            log(f"internal error on {self.command} {path[:200]}: {e!r}")
            self.rec.update(status="error", error="internal error")
            if self._sent:
                self.close_connection = True
            else:
                self._error(500, "internal error")
        finally:
            AUDIT.write(**(self.who or {}), **self.rec,
                        seconds=round(time.monotonic() - self.t0, 1))
            SERVICE.handler_finished()

    def _authenticate(self):
        scheme, _, token = self.headers.get("Authorization", "").strip().partition(" ")
        if scheme.lower() != "bearer":
            return None
        return TOKENS.lookup(token.strip())

    def _send_headers(self, status, ctype, length=None, extra=None):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        if length is None:
            self.send_header("Transfer-Encoding", "chunked")
        else:
            self.send_header("Content-Length", str(length))
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        if self.close_connection:
            self.send_header("Connection", "close")
        self.end_headers()
        self._sent = True

    def _json(self, status, obj, extra=None):
        body = (json.dumps(obj) + "\n").encode()
        self._send_headers(status, "application/json", len(body), extra)
        if self.command != "HEAD":
            self.wfile.write(body)

    def _error(self, status, message, allow=None):
        self._json(status, {"error": message}, {"Allow": allow} if allow else None)

    def _read_json(self, limit=MAX_BODY):
        """Return (body, None) or (None, (code, message))."""
        if "Transfer-Encoding" in self.headers:
            return None, (411, "Content-Length required")
        length = (self.headers.get("Content-Length") or "").strip()
        if not length.isdigit():
            return None, (411, "Content-Length required")
        if int(length) > limit:
            return None, (413, "request body too large")
        raw = self.rfile.read(int(length))
        try:
            body = json.loads(raw.decode("utf-8"))
        except UnicodeDecodeError:
            return None, (400, "request body is not valid UTF-8")
        except ValueError:
            return None, (400, "request body is not valid JSON")
        if not isinstance(body, dict):
            return None, (400, "request body must be a JSON object")
        return body, None

    def _install(self):
        self.rec["action"] = "install"
        body, err = self._read_json()
        if err is None:
            unknown = set(body) - {"name", "version"}
            name, version = body.get("name"), body.get("version")
            if unknown:
                err = (400, f"unknown field(s): {', '.join(sorted(unknown))} (only name and version)")
            elif not isinstance(name, str) or not INST.NAME_RE.fullmatch(name):
                err = (400, "invalid tool name")
            elif version is not None and (not isinstance(version, str) or not INST.VERSION_RE.fullmatch(version)):
                err = (400, "invalid version")
        if err is None:
            self.rec["name"] = name
            version, err = SERVICE.resolve(name, version)
        if err is not None:
            self.close_connection = True
            self.rec.update(status="denied" if err[0] == 403 else "error", error=err[1])
            return self._error(*err)
        self.rec["version"] = version

        if SERVICE.installed(name, version):
            self.rec["status"] = "ok"
            self.rec["error"] = None
            self.close_connection = True
            self._send_headers(200, "text/plain; charset=utf-8")
            self._chunk(f"{name} {version} is already installed\n{RESULT} ok already installed\n")
            self._chunk("")
            return

        job, attached = SERVICE.get_job(name, version, self.who)
        if job is None:
            self.close_connection = True
            self.rec["error"] = "the tools service is shutting down"
            return self._error(503, "the tools service is shutting down")
        AUDIT.write(**self.who, action="install", name=name, version=version,
                    status="attached" if attached else "started")
        self.close_connection = True
        self._send_headers(200, "text/plain; charset=utf-8")
        connected = self._chunk(f"{'Waiting for the running' if attached else 'Starting'} "
                                f"install of {name} {version}\n")
        sent = 0
        while True:
            with job.cond:
                job.cond.wait_for(lambda: job.done or len(job.lines) > sent, timeout=HEARTBEAT)
                lines = job.lines[sent:]
                done = job.done
            sent += len(lines)
            if connected:
                if lines:
                    connected = self._chunk("".join(l + "\n" for l in lines))
                elif not done:
                    mins = int(time.monotonic() - job.started) // 60
                    connected = self._chunk(f"  still installing ({mins} min)\n")
            if done:
                break
        if connected:
            connected = self._chunk(f"{RESULT} {job.result}\n") and self._chunk("")
        self.rec.update(status=job.status, error=job.error)
        if not connected:
            self.rec["client_disconnected"] = True

    def _propose(self):
        self.rec["action"] = "propose"
        self.close_connection = True
        if not SERVICE.cfg.proposals:
            self.rec["error"] = "proposals are not enabled"
            return self._error(503, "recipe proposals are not enabled in this tools service; ask the user "
                                    "to save the recipe as ~/.local/share/codebox/tools/recipes/NAME.toml")
        body, err = self._read_json(MAX_PROPOSE_BODY)
        recipe = name = message = None
        if err is None:
            unknown = set(body) - {"recipe", "name", "message"}
            recipe, name, message = body.get("recipe"), body.get("name"), body.get("message")
            if unknown:
                err = (400, f"unknown field(s): {', '.join(sorted(unknown))} (only recipe, name and message)")
            elif not isinstance(recipe, str) or not recipe.strip():
                err = (400, "recipe must be the recipe's TOML text")
            elif name is not None and (not isinstance(name, str) or not INST.NAME_RE.fullmatch(name)):
                err = (400, "invalid tool name")
            elif message is not None and not isinstance(message, str):
                err = (400, "message must be a string")
            elif message is not None and len(message) > MAX_MESSAGE:
                err = (400, f"message is longer than {MAX_MESSAGE} characters")
            elif message is not None and INST.bad_chars(message, ""):
                err = (400, "message must be one line of text without control characters")
        recipe_bytes = None
        if err is None:
            try:
                recipe_bytes = recipe.encode("utf-8")
            except UnicodeEncodeError:
                err = (400, "recipe is not valid UTF-8")
        if err is None and len(recipe_bytes) > MAX_RECIPE:
            err = (413, f"recipe is larger than {MAX_RECIPE // 1024} KiB")
        if err is None and name is None:
            try:
                parsed = tomllib.loads(recipe).get("name")
                if not isinstance(parsed, str):
                    err = (400, "the recipe has no name field (a string); add one or pass --name NAME")
            except tomllib.TOMLDecodeError:
                pass  # `check` reports it
        if err is None:
            self.rec["name"] = name
            with SERVICE.proposals_lock:
                if SERVICE.pending(self.who["instance"]) >= MAX_PENDING:
                    err = (429, f"this instance already has {MAX_PENDING} proposals waiting for the user; "
                                "ask them to review those first (`codebox tools proposals` on the host)")
                else:
                    summary, problem = SERVICE.check_recipe(recipe, name)
                    if problem:
                        err = (400, f"recipe rejected: {problem}")
                    else:
                        self.rec["name"] = summary["name"]
                        pid = SERVICE.store_proposal(recipe_bytes, summary, self.who, message or None)
        if err is not None:
            self.rec.update(status="denied" if err[0] == 429 else "error", error=err[1])
            return self._error(*err)
        self.rec.update(status="ok", id=pid)
        self._json(201, {"id": pid, "name": summary["name"], "summary": summary})

    def _chunk(self, text):
        """Send one chunk (empty text ends the body); False once the client is gone."""
        data = text.encode()
        try:
            self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
            return True
        except OSError:
            return False


class Server(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True
    request_queue_size = 64


def prepare_socket(path):
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return
    if not stat.S_ISSOCK(st.st_mode):
        fail(f"{path} exists and is not a socket")
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(1)
    try:
        s.connect(path)
        fail(f"another tools service is already listening on {path}")
    except OSError:
        os.unlink(path)  # stale socket from a previous run
    finally:
        s.close()


def main():
    global SERVICE, TOKENS, AUDIT, INST
    ap = argparse.ArgumentParser(description="codebox tools service (agent installs into the shared store)")
    ap.add_argument("--socket", required=True, help="unix socket path to listen on")
    ap.add_argument("--tokens", required=True, help="directory of <key>.json instance token files")
    ap.add_argument("--audit", required=True, help="directory for the monthly JSONL audit logs")
    ap.add_argument("--store", required=True, help="tools store (read-write)")
    ap.add_argument("--recipes", required=True, help="colon-separated recipe directories")
    ap.add_argument("--proposals", help="directory for recipe proposals (read-write); /propose is "
                                        "disabled without it")
    ap.add_argument("--max-store-size", type=int, default=0, metavar="BYTES",
                    help="refuse agent installs that would grow the store beyond BYTES (0: no limit)")
    ap.add_argument("--installer", default=INSTALLER, help=argparse.SUPPRESS)
    cfg = ap.parse_args()
    os.umask(0o022)
    if cfg.max_store_size < 0:
        fail("--max-store-size must be 0 (no limit) or more")
    if cfg.proposals:
        try:
            os.makedirs(cfg.proposals, mode=0o700, exist_ok=True)
            for entry in os.listdir(cfg.proposals):
                if entry.startswith(".tmp-"):
                    shutil.rmtree(os.path.join(cfg.proposals, entry), ignore_errors=True)
            probe = tempfile.mkdtemp(prefix=".tmp-", dir=cfg.proposals)
            os.rmdir(probe)
        except OSError as e:
            fail(f"cannot write recipe proposals in {cfg.proposals}: {e}")

    try:
        INST = load_installer(cfg.installer)
    except Exception as e:
        fail(f"cannot load the installer {cfg.installer}: {e}")
    AUDIT = Audit(cfg.audit)
    try:
        AUDIT.check()
    except OSError as e:
        fail(f"cannot write the audit log in {cfg.audit}: {e}")
    if not os.path.isdir(cfg.tokens):
        log(f"⚠️  Warning: token directory {cfg.tokens} does not exist; every request will get 401")
    TOKENS = Tokens(cfg.tokens)
    SERVICE = Service(cfg, INST)

    prepare_socket(cfg.socket)
    try:
        server = Server(cfg.socket, Handler)
        # The token is the authentication. World-writable so agents can connect even
        # when their uid maps differently (Sysbox user namespaces); only codebox
        # containers mount the socket's directory.
        os.chmod(cfg.socket, 0o666)
    except OSError as e:
        fail(f"cannot listen on {cfg.socket}: {e}")

    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    threading.Thread(target=server.serve_forever, name="http", daemon=True).start()
    quota = f", quota {cfg.max_store_size} bytes" if cfg.max_store_size else ""
    proposals = f", proposals {cfg.proposals}" if cfg.proposals else ""
    log(f"codebox tools service listening on {cfg.socket} (store {cfg.store}, recipes {cfg.recipes}"
        f"{quota}{proposals})")
    while not stop.wait(3600):
        pass
    log("shutting down")
    server.shutdown()
    SERVICE.shutdown()
    SERVICE.wait_handlers(3)
    server.server_close()
    try:
        os.unlink(cfg.socket)
    except OSError:
        pass
    sys.exit(0)


if __name__ == "__main__":
    main()
