#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# =============================================================================
#  bridge.py  -  the "hands" of the DeepSeek coding agent.
# -----------------------------------------------------------------------------
#  Runs INSIDE Alpine Linux (for example the iSH app on iPhone) and does ONE job:
#  receive a command from the app, run it inside /workspace, and send back
#
#      [EXIT_CODE]
#      0
#      [STDOUT]
#      ...what the command printed...
#      [STDERR]
#      ...what the command complained about...
#
#  Needs only Python 3 (no pip packages). Also uses node, git and (optionally)
#  gh if you ask the agent to use them.
#
#  Start it:        cd /workspace && python3 bridge.py
#  Stop it:         press Ctrl+C
#  Quick test:      open  http://127.0.0.1:8765/health in Safari
#
#  IN-APP MODE (iOS app only): the app has its own Python 3 and starts this
#  file with ZS_EMBEDDED=1. Then it listens on 127.0.0.1:8766 and runs /py
#  code inside the same Python (iOS does not allow starting other programs).
#  /linux, /node and /github still need this file in the iSH app (port 8765).
#
#  Replaces the Roblox-Studio / MCP bridge of ZeroScript-Free v1.9.2 (GPL-3.0).
#
#  SAFETY: this program lets whoever can reach it run shell commands. It only
#  listens on 127.0.0.1 (this device) by default, rejects requests that come
#  from web pages other than chat.deepseek.com, and needs a custom header that
#  ordinary web pages cannot send. Do NOT change HOST to 0.0.0.0 on a network
#  you do not fully trust.
# =============================================================================
import base64
import json
import mimetypes
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# ----------------------------------------------------------------------------
#  SETTINGS  (edit here, or set the environment variable of the same name)
# ----------------------------------------------------------------------------
EMBEDDED = os.environ.get("ZS_EMBEDDED") == "1"          # True = running inside the iOS app
EMBEDDED_ISH = os.environ.get("ZS_EMBEDDED_ISH") == "1"  # True = inside the app's embedded iSH
WORKSPACE = os.environ.get("ZS_WORKSPACE", "/workspace")  # where all work happens
HOST = os.environ.get("ZS_HOST", "127.0.0.1")             # 127.0.0.1 = this device only
PORT = int(os.environ.get("ZS_PORT", "8766" if EMBEDDED else "8765"))  # 8765 = iSH, 8766 = in-app
DEFAULT_TIMEOUT_S = int(os.environ.get("ZS_TIMEOUT", "120"))  # kill commands after this
MAX_STREAM_CHARS = int(os.environ.get("ZS_MAX_OUT", "30000"))  # per stdout / stderr
MAX_FILE_BYTES = int(os.environ.get("ZS_MAX_FILE_BYTES", str(8 * 1024 * 1024)))  # /file limit
ALLOWED_ORIGINS = {"https://chat.deepseek.com"}           # web pages allowed to call us
# GitHub token for `git push` / `gh`: put it in the env var GITHUB_TOKEN, or in
# a file whose path is below (the file is NOT inside /workspace, so it is never
# committed). Create one at https://github.com/settings/tokens (scope: "repo",
# plus "workflow" if the agent should edit workflow files).
TOKEN_FILE = os.environ.get("ZS_GITHUB_TOKEN_FILE", os.path.expanduser("~/.github_token"))

# git sub-commands accepted when the model forgets to write "git" first.
GIT_SUBCOMMANDS = {
    "status", "add", "commit", "push", "pull", "fetch", "clone", "init", "log",
    "diff", "branch", "checkout", "switch", "merge", "rebase", "remote", "config",
    "stash", "tag", "reset", "restore", "show",
}

ASKPASS_PATH = "/tmp/zs_git_askpass.sh"
_run_lock = threading.Lock()      # one command at a time
_current = {"proc": None}         # the running process (so /cancel can kill it)


# ----------------------------------------------------------------------------
#  Helpers
# ----------------------------------------------------------------------------
def read_token():
    """Returns the GitHub token or ''."""
    tok = os.environ.get("GITHUB_TOKEN", "").strip()
    if tok:
        return tok
    try:
        with open(TOKEN_FILE, "r", encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return ""


def write_token(token):
    """Saves or clears the GitHub token file. Returns an error text or None."""
    token = str(token or "").strip()
    try:
        if not token:
            try:
                os.remove(TOKEN_FILE)
            except FileNotFoundError:
                pass
            return None
        parent = os.path.dirname(TOKEN_FILE)
        if parent:
            os.makedirs(parent, exist_ok=True)
        fd = os.open(TOKEN_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(token + "\n")
        os.chmod(TOKEN_FILE, 0o600)
        return None
    except OSError as exc:
        return f"could not save the GitHub token: {exc}"

def ensure_askpass():
    """A tiny script git calls to get the username / password (token)."""
    script = (
        "#!/bin/sh\n"
        'case "$1" in\n'
        '  *sername*) echo "x-access-token" ;;\n'
        '  *) cat "$ZS_TOKEN_FILE" 2>/dev/null || echo "$GITHUB_TOKEN" ;;\n'
        "esac\n"
    )
    try:
        with open(ASKPASS_PATH, "w", encoding="utf-8") as fh:
            fh.write(script)
        os.chmod(ASKPASS_PATH, 0o700)
    except OSError as exc:
        print(f"[bridge] warning: could not write {ASKPASS_PATH}: {exc}")


def git_identity_missing():
    """True if git has no user.name / user.email configured."""
    if not shutil.which("git"):
        return False
    for key in ("user.name", "user.email"):
        r = subprocess.run(["git", "config", "--global", "--get", key],
                           capture_output=True, text=True)
        if not r.stdout.strip():
            return True
    return False


def base_env():
    env = dict(os.environ)
    env.update({
        "PYTHONUNBUFFERED": "1",
        "TERM": "dumb",
        "NO_COLOR": "1",
        "GIT_PAGER": "cat",
        "PAGER": "cat",
        "GIT_TERMINAL_PROMPT": "0",
    })
    env.pop("GITHUB_TOKEN", None)    # the token is NOT visible to /linux, /py, /node
    env.pop("GH_TOKEN", None)
    return env


def github_env():
    """Environment for /github only: lets git push and gh authenticate."""
    env = base_env()
    token = read_token()
    if token:
        env["GITHUB_TOKEN"] = token
        env["GH_TOKEN"] = token
        env["GIT_ASKPASS"] = ASKPASS_PATH
        env["ZS_TOKEN_FILE"] = TOKEN_FILE if os.path.exists(TOKEN_FILE) else "/dev/null"
    if GIT_IDENTITY_FALLBACK:
        env.setdefault("GIT_AUTHOR_NAME", "DeepSeek Agent")
        env.setdefault("GIT_AUTHOR_EMAIL", "agent@users.noreply.github.com")
        env.setdefault("GIT_COMMITTER_NAME", "DeepSeek Agent")
        env.setdefault("GIT_COMMITTER_EMAIL", "agent@users.noreply.github.com")
    return env


def clip(text, limit=MAX_STREAM_CHARS):
    """Keep the start and the end of very long output."""
    if len(text) <= limit:
        return text
    head = int(limit * 0.6)
    tail = limit - head
    omitted = len(text) - limit
    return (text[:head] + f"\n[... {omitted} characters omitted by bridge.py ...]\n" +
            text[-tail:])


def scrub(text):
    """Never let the GitHub token reach the AI."""
    tok = read_token()
    if tok and len(tok) > 6:
        text = text.replace(tok, "[TOKEN-HIDDEN]")
    return re.sub(r"\b(ghp_|gho_|ghu_|ghs_|ghr_|github_pat_)[A-Za-z0-9_]{20,}", "[TOKEN-HIDDEN]", text)


def format_result(code, out, err):
    out = scrub(clip(out or ""))
    err = scrub(clip(err or ""))
    return f"[EXIT_CODE]\n{code}\n[STDOUT]\n{out.rstrip()}\n[STDERR]\n{err.rstrip()}\n"


def error_result(message, code=2):
    return format_result(code, "", message)


# ----------------------------------------------------------------------------
#  Running a process (with timeout + kill)
# ----------------------------------------------------------------------------
def run_process(argv, cwd, env, timeout_s, stdin_text=None):
    """Runs argv, returns the formatted [EXIT_CODE]/[STDOUT]/[STDERR] text."""
    try:
        print(f"[bridge] spawning {argv[0]}…", flush=True)
        proc = subprocess.Popen(
            argv, cwd=cwd, env=env,
            stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, errors="replace",
            start_new_session=True,           # own process group -> can kill children too
        )
        print(f"[bridge] spawned pid {proc.pid}", flush=True)
    except FileNotFoundError:
        return error_result(f"command not found: {argv[0]}. Install it with: apk add {argv[0]}", 127)
    except OSError as exc:
        return error_result(f"could not start {argv[0]}: {exc}", 126)

    _current["proc"] = proc
    timed_out = False
    try:
        out, err = proc.communicate(input=stdin_text, timeout=timeout_s)
    except subprocess.TimeoutExpired as exc:
        timed_out = True
        print(f"[bridge] {argv[0]} timed out after {timeout_s}s; killing pid {proc.pid}", flush=True)
        def _text(value):
            if value is None:
                return ""
            return value.decode("utf-8", "replace") if isinstance(value, bytes) else value
        partial_out = _text(exc.output)
        partial_err = _text(exc.stderr)
        kill_group(proc)
        try:
            out, err = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            # A child can keep the pipes open. Do not hang the request forever.
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                try:
                    if stream is not None:
                        stream.close()
                except OSError:
                    pass
            try:
                proc.wait(timeout=5)
            except Exception:                                # noqa: BLE001
                pass
            out, err = partial_out, partial_err
    finally:
        _current["proc"] = None
    print(f"[bridge] {argv[0]} finished with code {proc.returncode}", flush=True)

    code = proc.returncode
    if timed_out:
        code = 124
        err = (err or "") + f"\n[bridge] timed out after {timeout_s}s and was killed."
    elif code is not None and code < 0:
        err = (err or "") + f"\n[bridge] process ended by signal {-code}."
    return format_result(code, out, err)


def kill_group(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError, OSError):
        try:
            proc.kill()
        except OSError:
            pass


# ----------------------------------------------------------------------------
#  The commands
# ----------------------------------------------------------------------------
def looks_like_file(arg, extensions):
    """A single line whose first word is a script file name (e.g. 'app.py --x')."""
    if "\n" in arg.strip():
        return None
    try:
        parts = shlex.split(arg.strip())
    except ValueError:
        return None
    if not parts:
        return None
    first = parts[0]
    if first.lower().endswith(extensions) and not re.search(r"[=()\[\]{};]", first):
        return parts
    return None


def cmd_script(interpreter, extensions, arg, timeout_s, module_hint=False):
    """/py and /node: run a file in /workspace, or run pasted code."""
    if not shutil.which(interpreter):
        return error_result(f"{interpreter} is not installed. Install it with: apk add "
                            f"{'python3' if interpreter == 'python3' else 'nodejs npm'}", 127)
    if not arg.strip():
        return error_result(f"/{'py' if interpreter == 'python3' else 'node'} needs code or a file name.")
    parts = looks_like_file(arg, extensions)
    env = base_env()
    if parts:
        path = parts[0] if os.path.isabs(parts[0]) else os.path.join(WORKSPACE, parts[0])
        if not os.path.isfile(path):
            return error_result(f"file not found: {parts[0]} (looked in {WORKSPACE})", 2)
        argv = [interpreter] + (["-u"] if interpreter == "python3" else []) + [path] + parts[1:]
        return run_process(argv, WORKSPACE, env, timeout_s)
    # Pasted code: feed it through stdin so imports of files in /workspace work.
    if interpreter == "python3":
        argv = ["python3", "-u", "-"]
    else:
        is_esm = bool(re.search(r"^\s*(import\s.+from\s|import\s*['\"{*]|export\s)", arg, re.M))
        argv = ["node"] + (["--input-type=module"] if is_esm else []) + ["-"]
    return run_process(argv, WORKSPACE, env, timeout_s, stdin_text=arg + "\n")


def cmd_linux(arg, timeout_s):
    """/linux: run a shell command (busybox ash) in /workspace."""
    if not arg.strip():
        return error_result("/linux needs a shell command, for example: /linux ls -la")
    return run_process(["/bin/sh", "-c", arg], WORKSPACE, base_env(), timeout_s)


def cmd_github(arg, timeout_s):
    """/github: git or gh, run directly (no shell), inside /workspace."""
    if not arg.strip():
        return error_result("/github needs a git or gh command, for example: /github git status")
    try:
        parts = shlex.split(arg.strip())
    except ValueError as exc:
        return error_result(f"could not read the command (check your quotes): {exc}")
    if parts[0] in GIT_SUBCOMMANDS:
        parts = ["git"] + parts
    if parts[0] not in ("git", "gh"):
        return error_result("/github only runs git or gh commands (for example: /github git status). "
                            "Use /linux for anything else.")
    if parts[0] == "gh" and not shutil.which("gh"):
        return error_result("gh (GitHub CLI) is not installed. Install it with: apk add github-cli "
                            "- or use plain git commands.", 127)
    if parts[0] == "git" and not shutil.which("git"):
        return error_result("git is not installed. Install it with: apk add git", 127)
    if parts[0] == "git" and any(p in ("push", "pull", "fetch", "clone") for p in parts[1:3]) and not read_token():
        # Not fatal (public clones work without a token) - just a helpful note.
        print("[bridge] note: no GitHub token found; pushing to GitHub will fail "
              f"(set GITHUB_TOKEN or create {TOKEN_FILE}).")
    return run_process(parts, WORKSPACE, github_env(), timeout_s)


# ----------------------------------------------------------------------------
#  IN-APP MODE: run /py code in this same Python (no subprocess on iOS)
# ----------------------------------------------------------------------------
_inapp = {"thread": None}


def _inapp_worker(source, filename, argv, result):
    """Runs the code and writes code/out/err into result."""
    import io
    import runpy
    import traceback
    buf_out = io.StringIO()
    buf_err = io.StringIO()
    old_argv, old_stdout, old_stderr = sys.argv, sys.stdout, sys.stderr
    sys.argv = argv
    sys.stdout, sys.stderr = buf_out, buf_err
    code = 0
    try:
        if filename is None:
            scope = {"__name__": "__main__", "__file__": "<pasted>"}
            exec(compile(source, "<pasted>", "exec"), scope, scope)
        else:
            runpy.run_path(filename, run_name="__main__")
    except SystemExit as exc:
        if exc.code is None:
            code = 0
        elif isinstance(exc.code, int):
            code = exc.code
        else:
            buf_err.write(str(exc.code) + "\n")
            code = 1
    except BaseException:                                 # noqa: BLE001
        buf_err.write(traceback.format_exc())
        code = 1
    finally:
        sys.argv, sys.stdout, sys.stderr = old_argv, old_stdout, old_stderr
        result["code"], result["out"], result["err"] = code, buf_out.getvalue(), buf_err.getvalue()


def cmd_py_inprocess(arg, timeout_s):
    """/py inside the app: run pasted code or a file.py in this Python."""
    if not arg.strip():
        return error_result("/py needs code or a file name.", 2)
    parts = looks_like_file(arg, (".py",))
    if parts:
        path = parts[0] if os.path.isabs(parts[0]) else os.path.join(WORKSPACE, parts[0])
        if not os.path.isfile(path):
            return error_result(f"file not found: {parts[0]} (looked in {WORKSPACE})", 2)
        try:
            with open(path, "r", encoding="utf-8") as fh:
                source = fh.read()
        except OSError as exc:
            return error_result(f"could not read {path}: {exc}", 2)
        argv = [parts[0]] + parts[1:]
        filename = path
    else:
        source = arg
        argv = ["-"]
        filename = None

    previous = _inapp.get("thread")
    if previous is not None and previous.is_alive():
        return error_result("A previous /py command is still running in the app. "
                            "Wait for it to finish.", 2)
    if WORKSPACE not in sys.path:
        sys.path.insert(0, WORKSPACE)

    result = {}
    worker = threading.Thread(target=_inapp_worker, args=(source, filename, argv, result), daemon=True)
    _inapp["thread"] = worker
    worker.start()
    worker.join(timeout_s)
    if worker.is_alive():
        return error_result(f"timed out after {timeout_s}s. The code is still running inside the app "
                            "and cannot be stopped. Use smaller code or a shorter loop.", 124)
    return format_result(result.get("code", 1), result.get("out", ""), result.get("err", ""))


def run_command(cmd, arg, timeout_s):
    cmd = (cmd or "").lower().strip().lstrip("/")
    arg = arg or ""
    if EMBEDDED:
        if cmd == "py":
            return cmd_py_inprocess(arg, timeout_s)
        return error_result(
            f"/{cmd} is not available in the in-app Python bridge. Only /py works here. "
            "Use /py to read and write files in the workspace, for example: "
            "/py open('notes.txt', 'w').write('hello') or /py script.py. "
            "/linux, /node and /github need bridge.py running in the iSH app.", 127)
    if cmd == "py":
        return cmd_script("python3", (".py",), arg, timeout_s)
    if cmd == "node":
        return cmd_script("node", (".js", ".mjs", ".cjs"), arg, timeout_s)
    if cmd == "linux":
        return cmd_linux(arg, timeout_s)
    if cmd == "github":
        return cmd_github(arg, timeout_s)
    return error_result(f"unknown command /{cmd}. Valid: /py /node /linux /github", 2)


# ----------------------------------------------------------------------------
#  HTTP server
# ----------------------------------------------------------------------------
def inapp_tool_versions():
    """Tools inside the app: only Python runs here (no subprocess on iOS)."""
    version = "%d.%d.%d" % sys.version_info[:3]
    return {"python3": "Python " + version + " (in-app)", "node": None, "git": None, "gh": None}


def tool_versions():
    if EMBEDDED:
        return inapp_tool_versions()
    info = {}
    for name, flag in (("python3", "--version"), ("node", "--version"),
                       ("git", "--version"), ("gh", "--version")):
        path = shutil.which(name)
        if not path:
            info[name] = None
            continue
        try:
            r = subprocess.run([path, flag], capture_output=True, text=True, timeout=10)
            info[name] = (r.stdout or r.stderr).strip().splitlines()[0]
        except Exception:                                    # noqa: BLE001
            info[name] = "installed"
    return info


class BridgeHTTPServer(ThreadingHTTPServer):
    """Local HTTP server that does not call socket.getfqdn().

    HTTPServer.server_bind() calls getfqdn() for a reverse DNS name. Inside
    embedded iSH that lookup can stall, so use the bind address as the name.
    """

    def server_bind(self):
        import socketserver
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


class Handler(BaseHTTPRequestHandler):
    server_version = "ZSBridge/1.0"

    # -- small utilities --------------------------------------------------
    def log_message(self, fmt, *args):      # quiet default logging
        pass

    def _origin_ok(self):
        origin = self.headers.get("Origin")
        return origin is None or origin in ALLOWED_ORIGINS

    def _host_ok(self):
        if HOST not in ("127.0.0.1", "localhost"):
            return True
        host = (self.headers.get("Host") or "").split(":")[0]
        return host in ("127.0.0.1", "localhost", "[::1]")

    def _cors(self):
        origin = self.headers.get("Origin")
        if origin in ALLOWED_ORIGINS:
            self.send_header("Access-Control-Allow-Origin", origin)
            self.send_header("Vary", "Origin")
            self.send_header("Access-Control-Allow-Headers", "Content-Type, X-ZS-Agent")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Private-Network", "true")

    def _send(self, status, body, ctype="text/plain; charset=utf-8"):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(status)
        self._cors()
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    # -- routes -----------------------------------------------------------
    def do_OPTIONS(self):                    # browser "preflight"
        if not (self._origin_ok() and self._host_ok()):
            return self._send(403, "forbidden")
        self.send_response(204)
        self._cors()
        self.end_headers()

    def do_GET(self):
        if not (self._origin_ok() and self._host_ok()):
            return self._send(403, "forbidden")
        if self.path.split("?")[0] == "/health":
            if EMBEDDED:
                body = json.dumps({"ok": True, "mode": "in-app", "runtime": "in-app",
                                   "workspace": WORKSPACE, "tools": inapp_tool_versions(),
                                   "github_token": bool(read_token())})
            else:
                body = json.dumps({"ok": True, "mode": "ish",
                                   "runtime": "embedded" if EMBEDDED_ISH else "ish",
                                   "workspace": WORKSPACE, "tools": tool_versions(),
                                   "github_token": bool(read_token())})
            return self._send(200, body, "application/json")
        return self._send(404, "not found")

    def do_POST(self):
        if not (self._origin_ok() and self._host_ok()):
            return self._send(403, "forbidden")
        if self.headers.get("X-ZS-Agent") != "1":
            return self._send(403, "missing X-ZS-Agent header")
        path = self.path.split("?")[0]
        try:
            length = int(self.headers.get("Content-Length") or 0)
            payload = json.loads(self.rfile.read(length) or b"{}")
        except (ValueError, json.JSONDecodeError):
            return self._send(400, "bad json")

        if path == "/cancel":
            proc = _current["proc"]
            if proc is not None:
                kill_group(proc)
                return self._send(200, "cancelled")
            return self._send(200, "nothing running")

        if path == "/token":
            error = write_token(payload.get("token", ""))
            if error:
                return self._send(500, error)
            token = read_token()
            print(f"[bridge] GitHub token {'updated' if token else 'cleared'}", flush=True)
            return self._send(200, "GitHub token saved." if token else "GitHub token cleared.")

        if path == "/file":
            return self._send(200, file_payload(payload.get("path", "")), "application/json")

        if path == "/clear":
            if EMBEDDED:
                previous = _inapp.get("thread")
                if previous is not None and previous.is_alive():
                    return self._send(409, "A /py command is still running. Wait for it to finish first.")
            with _run_lock:
                removed, err = clear_workspace()
            if err:
                return self._send(500, err)
            print(f"[bridge] cleared {removed} item(s) from {WORKSPACE}", flush=True)
            return self._send(200, f"Cleared {removed} item(s) from {WORKSPACE}")

        if path == "/run":
            cmd = str(payload.get("cmd", ""))
            arg = str(payload.get("arg", ""))
            try:
                timeout_s = max(1, min(int(payload.get("timeout") or DEFAULT_TIMEOUT_S), 3600))
            except (TypeError, ValueError):
                timeout_s = DEFAULT_TIMEOUT_S
            preview = arg.strip().split("\n")[0][:70]
            print(f"[bridge] /{cmd} {preview}", flush=True)
            with _run_lock:
                result = run_command(cmd, arg, timeout_s)
            first = result.split("\n")[1] if result.startswith("[EXIT_CODE]") else "?"
            print(f"[bridge]   -> exit {first}", flush=True)
            return self._send(200, result)

        return self._send(404, "not found")


# ----------------------------------------------------------------------------
#  /file and /clear helpers (used by the agent's file and clear buttons)
# ----------------------------------------------------------------------------
def workspace_file(path_text):
    """Returns (real_path, error) for a file inside WORKSPACE. No path escape."""
    rel = str(path_text or "").strip()
    if not rel or "\x00" in rel:
        return None, "missing file path"
    root = os.path.realpath(WORKSPACE)
    candidate = rel if os.path.isabs(rel) else os.path.join(root, rel)
    real = os.path.realpath(candidate)
    try:
        inside = os.path.commonpath([root, real]) == root
    except ValueError:
        inside = False
    if not inside:
        return None, f"path is outside the workspace: {rel}"
    if not os.path.isfile(real):
        return None, f"file not found: {rel}"
    return real, None


def file_payload(path_text):
    """Returns JSON text with one workspace file as base64 (for attachments)."""
    real, err = workspace_file(path_text)
    if err:
        return json.dumps({"ok": False, "error": err})
    try:
        size = os.path.getsize(real)
        if size > MAX_FILE_BYTES:
            return json.dumps({"ok": False, "error": f"file is too big ({size} bytes). "
                               f"Send a file under {MAX_FILE_BYTES} bytes, or split it."})
        with open(real, "rb") as fh:
            raw = fh.read()
    except OSError as exc:
        return json.dumps({"ok": False, "error": f"could not read {path_text}: {exc}"})
    mime = mimetypes.guess_type(real)[0] or "application/octet-stream"
    return json.dumps({"ok": True, "name": os.path.basename(real), "size": len(raw),
                       "mime": mime, "data": base64.b64encode(raw).decode("ascii")})


def clear_workspace():
    """Deletes every file and folder inside WORKSPACE. Returns (removed, error)."""
    removed = 0
    try:
        names = os.listdir(WORKSPACE)
    except OSError as exc:
        return 0, f"could not read the workspace: {exc}"
    for name in names:
        path = os.path.join(WORKSPACE, name)
        try:
            if os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path)
            else:
                os.remove(path)
            removed += 1
        except OSError as exc:
            return removed, f"could not remove {name}: {exc}"
    return removed, None


# ----------------------------------------------------------------------------
#  Start-up
# ----------------------------------------------------------------------------
def main():
    global WORKSPACE, GIT_IDENTITY_FALLBACK
    print("[bridge] starting local bridge…", flush=True)
    try:
        os.makedirs(WORKSPACE, exist_ok=True)
    except OSError as exc:
        fallback = os.path.join(os.path.expanduser("~"), "workspace")
        print(f"[bridge] cannot create {WORKSPACE} ({exc}); using {fallback} instead.")
        WORKSPACE = fallback
        os.makedirs(WORKSPACE, exist_ok=True)
    if not EMBEDDED:
        ensure_askpass()
    GIT_IDENTITY_FALLBACK = False if EMBEDDED else git_identity_missing()
    print(f"[bridge] workspace ready: {WORKSPACE}", flush=True)

    try:
        print(f"[bridge] binding {HOST}:{PORT}…", flush=True)
        server = BridgeHTTPServer((HOST, PORT), Handler)
    except OSError as exc:
        print(f"[bridge] cannot listen on {HOST}:{PORT}: {exc}")
        print("         Is another bridge.py already running? Close it, or change PORT.")
        sys.exit(1)
    print("[bridge] local server is listening", flush=True)

    print("=" * 60)
    print(" DeepSeek Agent bridge is running" + (" (in-app Python)" if EMBEDDED else ""))
    print(f"   address   : http://{HOST}:{PORT}   (test: /health)")
    print(f"   workspace : {WORKSPACE}")
    for name, ver in tool_versions().items():
        print(f"   {name:8}  : {ver or 'NOT INSTALLED'}")
    print(f"   github    : {'token found' if read_token() else 'no token (pushing will fail)'}")
    print(" Press Ctrl+C to stop.")
    print("=" * 60, flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n[bridge] stopped.")


GIT_IDENTITY_FALLBACK = False

if __name__ == "__main__":
    main()
