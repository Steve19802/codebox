#!/usr/bin/env python3
"""codebox exchange: audited HTTP file exchange between codebox instances.

Agents authenticate with a per-instance bearer token (one file per alias in
EXCHANGE_TOKENS), publish immutable, versioned artifacts under their own alias
and read anything published on the network. Every request except /health is
appended to the JSONL audit log. Python standard library only.

Storage: <data>/<alias>/<name...>/@v/<N> (content) and <N>.json (metadata).
A version is visible only once BOTH files exist. The content is renamed into
place first and the metadata last, so readers never see a partial version;
retention deletes in the opposite order. @v/.last holds the highest version
ever allocated, so numbers are never reused even after every version expired.
"""

import datetime as dt
import hashlib
import hmac
import http.server
import json
import os
import re
import shutil
import signal
import sys
import tempfile
import threading
import urllib.parse

CHUNK = 1024 * 1024
MAX_NAME_LEN = 512
MAX_SEGMENT_LEN = 255
RETENTION_MAX_INTERVAL = 3600
LAST_FILE = ".last"  # highest version ever allocated for a name; kept by retention
ALIAS_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,62}")
SEGMENT_RE = re.compile(r"[A-Za-z0-9._-]+")
VERSION_RE = re.compile(r"[1-9][0-9]{0,17}")
VERSION_FILE_RE = re.compile(r"([1-9][0-9]{0,17})(\.json)?")
RETENTION_UNITS = {"s": 1, "m": 60, "h": 3600, "d": 86400}
SIZE_UNITS = {"": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40}


def fail(message):
    print(f"🛑 Error: {message}", file=sys.stderr)
    sys.exit(1)


def log(message):
    sys.stderr.write(f"{iso(utc_now())} {message}\n")
    sys.stderr.flush()


def env(name, default=""):
    return os.environ.get(name, "").strip() or default


def utc_now():
    return dt.datetime.now(dt.UTC)


def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(value):
    try:
        return dt.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.UTC)
    except (TypeError, ValueError):
        return None


def parse_port(raw):
    if not re.fullmatch(r"[0-9]{1,5}", raw) or not 1 <= int(raw) <= 65535:
        fail(f"invalid EXCHANGE_PORT {raw!r}: expected an integer between 1 and 65535")
    return int(raw)


def parse_retention(raw):
    if not raw:
        return None
    m = re.fullmatch(r"([0-9]{1,12})([smhd])", raw)
    if not m or int(m[1]) == 0:
        fail(f"invalid EXCHANGE_RETENTION {raw!r}: expected <int><s|m|h|d> greater than zero "
             "(e.g. 30d, 12h), or empty to keep forever")
    return int(m[1]) * RETENTION_UNITS[m[2]]


def parse_size(raw):
    if not raw:
        return None
    m = re.fullmatch(r"([0-9]{1,15})([KMGT]?)", raw)
    if not m or int(m[1]) == 0:
        fail(f"invalid EXCHANGE_MAX_FILE_SIZE {raw!r}: expected <int>[K|M|G|T] greater than zero "
             "(e.g. 512M, 2G, 1048576), or empty for unlimited")
    return int(m[1]) * SIZE_UNITS[m[2]]


def valid_alias(alias):
    return bool(ALIAS_RE.fullmatch(alias))


def valid_name(name):
    if not name or len(name) > MAX_NAME_LEN or "@" in name:
        return False
    # Segments starting with "." also rule out "." and ".."; 255 is the usual filesystem limit.
    return all(SEGMENT_RE.fullmatch(seg) and not seg.startswith(".") and len(seg) <= MAX_SEGMENT_LEN
               for seg in name.split("/"))


def unlink_quiet(path):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass


class Audit:
    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()

    def check(self):
        os.makedirs(os.path.dirname(self.path) or ".", exist_ok=True)
        os.close(os.open(self.path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600))

    def write(self, **fields):
        record = {"time": iso(utc_now()), "alias": None, "remote": None, "action": None,
                  "name": None, "version": None, "size": None, "sha256": None, "status": None}
        record.update(fields)
        line = (json.dumps(record, separators=(",", ":")) + "\n").encode()
        try:
            with self.lock:
                fd = os.open(self.path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
                try:
                    os.write(fd, line)
                finally:
                    os.close(fd)
        except OSError as e:
            log(f"audit write failed: {e}")


class Tokens:
    """Maps bearer tokens to aliases. Re-scanned on every lookup: the directory is
    tiny and token files may be rewritten in place without a directory mtime change."""

    def __init__(self, path):
        self.path = path

    def lookup(self, token):
        if not token:
            return None
        wanted = token.encode()
        match = None
        try:
            entries = list(os.scandir(self.path))
        except OSError:
            return None
        for entry in entries:
            if not valid_alias(entry.name) or not entry.is_file(follow_symlinks=False):
                continue
            try:
                with open(entry.path, "rb") as f:
                    secret = f.read(4096).strip()
            except OSError:
                continue
            if secret and hmac.compare_digest(secret, wanted):
                if match is not None:
                    return None  # the same token for two aliases is ambiguous; trust neither
                match = entry.name
        return match


class Store:
    def __init__(self, root):
        self.root = os.path.realpath(root)
        self.tmp = os.path.join(self.root, ".tmp")
        self.lock = threading.Lock()

    def reset_tmp(self):
        os.makedirs(self.tmp, exist_ok=True)
        for entry in os.scandir(self.tmp):
            if entry.is_dir(follow_symlinks=False):
                shutil.rmtree(entry.path)
            else:
                os.unlink(entry.path)

    def vdir(self, alias, name):
        path = os.path.realpath(os.path.join(self.root, alias, *name.split("/"), "@v"))
        if not path.startswith(self.root + os.sep) or path.startswith(self.tmp + os.sep):
            raise ValueError(f"path escapes the data directory: {alias}/{name}")
        return path

    @staticmethod
    def versions(vdir):
        try:
            names = set(os.listdir(vdir))
        except (FileNotFoundError, NotADirectoryError):
            return []
        return sorted(int(n) for n in names if VERSION_RE.fullmatch(n) and f"{n}.json" in names)

    @staticmethod
    def read_meta(vdir, version):
        try:
            with open(os.path.join(vdir, f"{version}.json"), encoding="utf-8") as f:
                meta = json.load(f)
        except (OSError, ValueError):
            return None
        return meta if isinstance(meta, dict) else None

    def new_temp(self):
        return tempfile.mkstemp(dir=self.tmp, prefix="upload-")

    def _write_atomic(self, dest, text):
        fd, tmp = tempfile.mkstemp(dir=self.tmp, prefix="meta-")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(text)
                f.flush()
                os.fsync(f.fileno())
            os.rename(tmp, dest)
        except BaseException:
            unlink_quiet(tmp)
            raise

    def _write_json_atomic(self, dest, obj):
        self._write_atomic(dest, json.dumps(obj, separators=(",", ":")) + "\n")

    @staticmethod
    def read_last(vdir):
        try:
            with open(os.path.join(vdir, LAST_FILE), encoding="ascii") as f:
                raw = f.read(32).strip()
        except (OSError, ValueError):
            return 0
        return int(raw) if VERSION_RE.fullmatch(raw) else 0

    def commit(self, tmp_path, alias, name, size, sha256):
        vdir = self.vdir(alias, name)
        with self.lock:
            os.makedirs(vdir, exist_ok=True)
            # Count orphaned content files (no .json) too, and the persisted counter, so a
            # number is never reused, not even after retention expired every version.
            taken = [int(m[1]) for n in os.listdir(vdir) if (m := VERSION_FILE_RE.fullmatch(n))]
            version = max(self.read_last(vdir), *taken, 0) + 1
            meta = {"name": f"{alias}/{name}", "version": version, "size": size,
                    "sha256": sha256, "time": iso(utc_now()), "publisher": alias}
            self._write_atomic(os.path.join(vdir, LAST_FILE), f"{version}\n")
            os.rename(tmp_path, os.path.join(vdir, str(version)))
            self._write_json_atomic(os.path.join(vdir, f"{version}.json"), meta)
        return meta

    def items(self, prefix=""):
        out = []
        try:
            aliases = sorted(os.listdir(self.root))
        except OSError:
            return out
        for alias in aliases:
            if not valid_alias(alias):
                continue
            if not (alias.startswith(prefix) or prefix.startswith(alias + "/")):
                continue
            adir = os.path.join(self.root, alias)
            for dirpath, dirnames, _ in os.walk(adir):
                if "@v" in dirnames:
                    rel = os.path.relpath(dirpath, adir)
                    name = f"{alias}/{rel.replace(os.sep, '/')}"
                    if rel != "." and name.startswith(prefix):
                        vdir = os.path.join(dirpath, "@v")
                        for version in self.versions(vdir):
                            meta = self.read_meta(vdir, version)
                            if meta is not None:
                                out.append({"name": name, "version": version, "size": meta.get("size"),
                                            "sha256": meta.get("sha256"), "time": meta.get("time")})
                dirnames[:] = [d for d in dirnames if not d.startswith((".", "@"))]
        out.sort(key=lambda i: (i["name"], i["version"]))
        return out

    def expire(self, max_age, audit):
        cutoff = utc_now() - dt.timedelta(seconds=max_age)
        with self.lock:
            for dirpath, dirnames, filenames in os.walk(self.root):
                if dirpath == self.root:
                    dirnames[:] = [d for d in dirnames if valid_alias(d)]
                if os.path.basename(dirpath) != "@v":
                    continue
                dirnames[:] = []
                name = os.path.relpath(os.path.dirname(dirpath), self.root).replace(os.sep, "/")
                files = set(filenames)
                versions = sorted({int(m[1]) for n in filenames if (m := VERSION_FILE_RE.fullmatch(n))})
                for version in versions:
                    content = os.path.join(dirpath, str(version))
                    meta_path = content + ".json"
                    try:
                        if f"{version}.json" in files:
                            meta = self.read_meta(dirpath, version) or {}
                            when = parse_iso(meta.get("time")) or dt.datetime.fromtimestamp(
                                os.stat(meta_path).st_mtime, dt.UTC)
                            if when >= cutoff:
                                continue
                            os.unlink(meta_path)  # hide the version before removing its content
                            unlink_quiet(content)
                            audit(action="expire", name=name, version=version,
                                  size=meta.get("size"), sha256=meta.get("sha256"))
                        elif str(version) in files:
                            # Content left behind by a crash between the two renames.
                            st = os.stat(content)
                            if dt.datetime.fromtimestamp(st.st_mtime, dt.UTC) >= cutoff:
                                continue
                            os.unlink(content)
                            audit(action="expire", name=name, version=version, size=st.st_size)
                    except FileNotFoundError:
                        continue
            # rmdir only succeeds on truly empty directories; an @v holding .last stays.
            for dirpath, _, _ in os.walk(self.root, topdown=False):
                if dirpath == self.root or dirpath == self.tmp or dirpath.startswith(self.tmp + os.sep):
                    continue
                try:
                    os.rmdir(dirpath)
                except OSError:
                    pass


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "codebox-exchange"
    sys_version = ""
    timeout = 300

    def handle_expect_100(self):
        # "100 Continue" is sent by _put once the upload is authorised and size-checked.
        return True

    def log_request(self, code="-", size="-"):
        pass

    def log_message(self, format, *args):
        log(f"{self.client_address[0]} {format % args}")

    def do_GET(self):
        self._dispatch()

    do_PUT = do_POST = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = do_GET

    def send_error(self, code, message=None, explain=None):
        # Only reached for errors raised by BaseHTTPRequestHandler itself
        # (malformed request line, oversized headers, unsupported method, ...).
        self.close_connection = True
        self.rec = {"action": "error", "status": code}
        message = message or self.responses.get(code, ("error",))[0]
        try:
            self._json(code, {"error": message})
        except OSError:
            pass
        AUDIT.write(remote=self.client_address[0], action="error", status=code)
        self._log_line()

    def _dispatch(self):
        self.rec = {"action": "error", "status": None}
        self.alias = None
        self._sent = False
        path, _, query = self.path.partition("?")
        if path == "/health":
            if self.command == "GET":
                self._json(200, {"ok": True})
            else:
                self._error(405, "method not allowed", allow="GET")
            self._log_line()
            return
        self.alias = self._authenticate()
        try:
            self._route(path, query)
        except (ConnectionError, TimeoutError):
            self.rec["action"] = "error"
            self.close_connection = True
        except Exception as e:
            log(f"internal error on {self.command} {path[:200]}: {e!r}")
            self.rec["action"] = "error"
            if self._sent:
                self.close_connection = True
            else:
                self._error(500, "internal error")
        finally:
            AUDIT.write(alias=self.alias, remote=self.client_address[0], **self.rec)
            self._log_line()

    def _log_line(self):
        rec = getattr(self, "rec", {})
        path = getattr(self, "path", "-")
        log(f"{self.client_address[0]} {self.command or '-'} {path[:200]} "
            f"{rec.get('status') or '-'} {getattr(self, 'alias', None) or '-'}")

    def _authenticate(self):
        scheme, _, token = self.headers.get("Authorization", "").strip().partition(" ")
        if scheme.lower() != "bearer":
            return None
        return TOKENS.lookup(token.strip())

    def _send_headers(self, status, ctype, length, extra=None):
        self.rec["status"] = status
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(length))
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        if self.command == "PUT" and status >= 400:
            # The request body may be unread; do not try to parse it as the next request.
            self.close_connection = True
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

    def _route(self, path, query):
        if path in ("/whoami", "/list"):
            allowed = "GET"
        elif path.startswith("/a/"):
            allowed = "GET, PUT"
        else:
            return self._error(404, "not found")
        if self.command not in allowed.split(", "):
            return self._error(405, "method not allowed", allow=allowed)
        if self.alias is None:
            self.rec["action"] = "denied"
            return self._error(401, "missing or unknown token")
        if path == "/whoami":
            self.rec["action"] = "whoami"
            return self._json(200, {"alias": self.alias})
        if path == "/list":
            return self._list(query)
        return self._artifact(path[len("/a/"):], query)

    def _list(self, query):
        self.rec["action"] = "list"
        prefixes = urllib.parse.parse_qs(query, keep_blank_values=True).get("prefix", [""])
        if len(prefixes) != 1:
            return self._error(400, "prefix given more than once")
        self.rec["name"] = prefixes[0] or None
        self._json(200, {"items": STORE.items(prefixes[0])})

    def _artifact(self, rest, query):
        self.rec["action"] = "put" if self.command == "PUT" else "get"
        self.rec["name"] = rest[:MAX_NAME_LEN + 70]
        alias, _, name = rest.partition("/")
        if not valid_alias(alias):
            return self._error(400, "invalid alias")
        if not valid_name(name):
            return self._error(400, "invalid name: use segments of [A-Za-z0-9._-] separated by '/', "
                                    "not starting with '.', at most 255 characters each and 512 in total")
        try:
            vdir = STORE.vdir(alias, name)
        except ValueError:
            return self._error(400, "invalid name")
        if self.command == "PUT":
            return self._put(alias, name)
        return self._get(vdir, query)

    def _put(self, alias, name):
        if alias != self.alias:
            self.rec["action"] = "denied"
            return self._error(403, f"you can only publish under {self.alias}/")
        length = self.headers.get("Content-Length")
        if "Transfer-Encoding" in self.headers or length is None:
            return self._error(411, "Content-Length required (chunked uploads are not supported)")
        length = length.strip()
        if not re.fullmatch(r"[0-9]{1,19}", length):
            return self._error(400, "invalid Content-Length")
        length = int(length)
        self.rec["size"] = length
        if CFG["max_size"] is not None and length > CFG["max_size"]:
            return self._error(413, f"file too large: {length} bytes exceeds the limit of {CFG['max_size']} bytes")
        if self.headers.get("Expect", "").lower() == "100-continue":
            self.send_response_only(100)
            self.end_headers()

        fd, tmp = STORE.new_temp()
        digest = hashlib.sha256()
        received = 0
        try:
            with os.fdopen(fd, "wb") as f:
                buf = memoryview(bytearray(CHUNK))
                while received < length:
                    n = self.rfile.readinto(buf[:min(CHUNK, length - received)])
                    if not n:
                        raise ConnectionError("client closed the connection mid-upload")
                    digest.update(buf[:n])
                    f.write(buf[:n])
                    received += n
                f.flush()
                os.fsync(f.fileno())
            meta = STORE.commit(tmp, alias, name, length, digest.hexdigest())
        except (ConnectionError, TimeoutError) as e:
            unlink_quiet(tmp)
            log(f"{self.client_address[0]} upload of {alias}/{name} aborted after {received} bytes: {e}")
            self.rec.update(action="error", size=received)
            self.close_connection = True
            return
        except BaseException:
            unlink_quiet(tmp)
            raise
        self.rec.update(name=meta["name"], version=meta["version"], sha256=meta["sha256"])
        self._json(201, {k: meta[k] for k in ("name", "version", "size", "sha256", "time")})

    def _get(self, vdir, query):
        requested = urllib.parse.parse_qs(query, keep_blank_values=True).get("v")
        if requested is None:
            versions = STORE.versions(vdir)
            if not versions:
                return self._error(404, "not found")
            version = versions[-1]
        elif len(requested) != 1 or not VERSION_RE.fullmatch(requested[0]):
            return self._error(400, "invalid version")
        else:
            version = int(requested[0])
        self.rec["version"] = version
        meta = STORE.read_meta(vdir, version)
        if meta is None:
            return self._error(404, "not found")
        try:
            f = open(os.path.join(vdir, str(version)), "rb", buffering=0)
        except FileNotFoundError:
            return self._error(404, "not found")
        with f:
            size = os.fstat(f.fileno()).st_size
            self.rec.update(size=size, sha256=meta.get("sha256"))
            self._send_headers(200, "application/octet-stream", size, {
                "X-Codebox-Version": str(version), "X-Codebox-Sha256": str(meta.get("sha256"))})
            if self.command == "HEAD":
                return
            buf = memoryview(bytearray(CHUNK))
            while n := f.readinto(buf):
                self.wfile.write(buf[:n])


def retention_loop(max_age, stop):
    interval = min(RETENTION_MAX_INTERVAL, max_age)
    while True:
        try:
            STORE.expire(max_age, AUDIT.write)
        except Exception as e:
            log(f"retention pass failed: {e!r}")
        if stop.wait(interval):
            return


def main():
    global CFG, STORE, TOKENS, AUDIT
    CFG = {
        "port": parse_port(env("EXCHANGE_PORT", "4097")),
        "data": env("EXCHANGE_DATA", "/data"),
        "tokens": env("EXCHANGE_TOKENS", "/tokens"),
        "audit": env("EXCHANGE_AUDIT", "/audit/audit.jsonl"),
        "retention": parse_retention(env("EXCHANGE_RETENTION")),
        "max_size": parse_size(env("EXCHANGE_MAX_FILE_SIZE")),
    }
    STORE = Store(CFG["data"])
    TOKENS = Tokens(CFG["tokens"])
    AUDIT = Audit(CFG["audit"])
    try:
        os.makedirs(STORE.root, exist_ok=True)
        STORE.reset_tmp()
    except OSError as e:
        fail(f"cannot prepare data directory {CFG['data']}: {e}")
    try:
        AUDIT.check()
    except OSError as e:
        fail(f"cannot write audit log {CFG['audit']}: {e}")
    if not os.path.isdir(CFG["tokens"]):
        log(f"⚠️  Warning: token directory {CFG['tokens']} does not exist; every request will get 401")

    http.server.ThreadingHTTPServer.request_queue_size = 64
    try:
        server = http.server.ThreadingHTTPServer(("0.0.0.0", CFG["port"]), Handler)
    except OSError as e:
        fail(f"cannot listen on port {CFG['port']}: {e}")

    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    threading.Thread(target=server.serve_forever, name="http", daemon=True).start()
    if CFG["retention"] is not None:
        threading.Thread(target=retention_loop, args=(CFG["retention"], stop),
                         name="retention", daemon=True).start()
    log(f"codebox exchange listening on 0.0.0.0:{CFG['port']} "
        f"(retention={env('EXCHANGE_RETENTION') or 'forever'}, "
        f"max file size={env('EXCHANGE_MAX_FILE_SIZE') or 'unlimited'})")
    while not stop.wait(3600):
        pass
    log("shutting down")
    server.shutdown()
    server.server_close()
    sys.exit(0)


if __name__ == "__main__":
    main()
