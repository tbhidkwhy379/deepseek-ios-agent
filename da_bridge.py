#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# =============================================================================
#  da_bridge.py  -  the "hands" of the DeepSeek coding agent.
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
#  Start it:        cd /workspace && python3 da_bridge.py
#  Stop it:         press Ctrl+C
#  Quick test:      open  http://127.0.0.1:8765/health in Safari
#
#  IN-APP MODE (iOS app only): the app has its own Python 3 and starts this
#  file with DA_EMBEDDED=1. Then it listens on 127.0.0.1:8766 and runs /py
#  code inside the same Python (iOS does not allow starting other programs).
#  /linux, /node and /github still need this file in the iSH app (port 8765).
#
#  Replaces the Roblox-Studio / MCP bridge of DeepSeek Agent v1.9.2 (GPL-3.0).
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
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# ----------------------------------------------------------------------------
#  SETTINGS  (edit here, or set the environment variable of the same name)
# ----------------------------------------------------------------------------
EMBEDDED = os.environ.get("DA_EMBEDDED") == "1"          # True = running inside the iOS app
EMBEDDED_ISH = os.environ.get("DA_EMBEDDED_ISH") == "1"  # True = inside the app's embedded iSH
WORKSPACE = os.environ.get("DA_WORKSPACE", "/workspace")  # where all work happens
HOST = os.environ.get("DA_HOST", "127.0.0.1")             # 127.0.0.1 = this device only
PORT = int(os.environ.get("DA_PORT", "8766" if EMBEDDED else "8765"))  # 8765 = iSH, 8766 = in-app
DEFAULT_TIMEOUT_S = int(os.environ.get("DA_TIMEOUT", "120"))  # kill commands after this
MAX_STREAM_CHARS = int(os.environ.get("DA_MAX_OUT", "30000"))  # per stdout / stderr
MAX_FILE_BYTES = int(os.environ.get("DA_MAX_FILE_BYTES", str(8 * 1024 * 1024)))  # /file limit
ALLOWED_ORIGINS = {"https://chat.deepseek.com"}           # web pages allowed to call us
# GitHub token for `git push` / `gh`: put it in the env var GITHUB_TOKEN, or in
# a file whose path is below (the file is NOT inside /workspace, so it is never
# committed). Create one at https://github.com/settings/tokens (scope: "repo",
# plus "workflow" if the agent should edit workflow files).
TOKEN_FILE = os.environ.get("DA_GITHUB_TOKEN_FILE", os.path.expanduser("~/.github_token"))

# Core app files and system paths the agent must never read or change.
PROTECTED_FILENAMES = (
    "da_bridge.py", "LinuxRuntimeManager.swift", "ISHHost.m", "ISHHost.h",
    "PythonBridge.m", "PythonBridge.h", "DeepSeekAgentApp.swift", "updater.swift",
    "DAUpdater", "update_manifest.json", "Updates", ".staging", ".backup",
    "build_rootfs.sh", "build_ish_ios.sh", "project.yml", "Info.plist",
    "AppBridging.h", "source.json", "ish-rootfs", ".github/workflows",
    "meta.db",
)
PROTECTED_WORKSPACE_NAMES = {
    "da_bridge.py", "da_bridge.pyc", "linuxruntimemanager.swift", "ishhost.m",
    "pythonbridge.m", "deepseekagentapp.swift", "updater.swift", "daupdater",
    "update_manifest.json", "updates", ".staging", ".backup",
    "build_rootfs.sh", "build_ish_ios.sh", "project.yml", "info.plist", "source.json", ".github",
}
_PROTECTED_SYSTEM_RE = re.compile(r"(?<![\w.-])/(?:etc|usr|bin|sbin|lib|boot|proc|sys|dev|root)(?:/|\b)")
_wait_cancel = threading.Event()


# git sub-commands accepted when the model forgets to write "git" first.
GIT_SUBCOMMANDS = {
    "status", "add", "commit", "push", "pull", "fetch", "clone", "init", "log",
    "diff", "branch", "checkout", "switch", "merge", "rebase", "remote", "config",
    "stash", "tag", "reset", "restore", "show",
}

ASKPASS_PATH = "/tmp/da_git_askpass.sh"
_run_lock = threading.Lock()      # one command at a time
_current = {"proc": None}         # the running process (so /cancel can kill it)
_wait_cancel = threading.Event()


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
        '  *) cat "$DA_TOKEN_FILE" 2>/dev/null || echo "$GITHUB_TOKEN" ;;\n'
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
        env["DA_TOKEN_FILE"] = TOKEN_FILE if os.path.exists(TOKEN_FILE) else "/dev/null"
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
    return (text[:head] + f"\n[... {omitted} characters omitted by da_bridge.py ...]\n" +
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
#  Protection helpers (core files and system paths)
# ----------------------------------------------------------------------------
def protection_error(text):
    """Returns an error message if text names a protected core file/path."""
    s = str(text or "")
    for name in PROTECTED_FILENAMES:
        # Match the name only as a whole path component / token, so a user file
        # that merely shares a name (e.g. in a different folder) is not blocked.
        pattern = re.compile(r"(?<![A-Za-z0-9._-])" + re.escape(name) + r"(?![A-Za-z0-9._-])")
        if pattern.search(s):
            return f"Blocked: {name} is a protected core file or folder."
    m = _PROTECTED_SYSTEM_RE.search(s)
    if m:
        return f"Blocked: {m.group(0)} is a protected system path."
    if TOKEN_FILE and TOKEN_FILE in s:
        return "Blocked: the GitHub token file is protected."
    return None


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


def cmd_wait(arg, timeout_s):
    """/wait <seconds>: pauses, then returns a clear completion message."""
    raw = (arg or "").strip().split()[0] if (arg or "").strip() else ""
    if not raw.isdigit():
        return error_result("/wait needs a whole number of seconds, for example: /wait 30", 2)
    seconds = int(raw)
    if seconds < 1 or seconds > 300:
        return error_result("/wait must be between 1 and 300 seconds.", 2)
    _wait_cancel.clear()
    import time as _time
    end = _time.monotonic() + seconds
    while True:
        left = end - _time.monotonic()
        if left <= 0:
            break
        if _wait_cancel.wait(timeout=min(0.25, left)):
            return error_result(f"Wait cancelled after {seconds}s.", 130)
    return format_result(0, f"Wait finished ({seconds}s)", "")


def cmd_download(arg, timeout_s):
    """/download <url> [path]: downloads one file into /workspace and waits."""
    import urllib.parse
    import urllib.request
    try:
        parts = shlex.split(arg or "")
    except ValueError as exc:
        return error_result(f"/download arguments are invalid: {exc}", 2)
    if not parts:
        return error_result("/download needs a URL, for example: /download https://example.com/file.zip", 2)
    url = parts[0]
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        return error_result("/download only accepts http:// or https:// URLs.", 2)
    dest = parts[1] if len(parts) > 1 else os.path.basename(parsed.path) or "download.bin"
    blocked = protection_error(dest)
    if blocked:
        return error_result(blocked, 126)
    root = os.path.realpath(WORKSPACE)
    target = dest if os.path.isabs(dest) else os.path.join(root, dest)
    real = os.path.realpath(target)
    try:
        inside = os.path.commonpath([root, real]) == root
    except ValueError:
        inside = False
    if not inside:
        return error_result(f"download path is outside the workspace: {dest}", 126)
    tmp = real + ".part"
    total = 0
    try:
        os.makedirs(os.path.dirname(real) or root, exist_ok=True)
        req = urllib.request.Request(url, headers={"User-Agent": "DeepSeekAgent/1.0"})
        with urllib.request.urlopen(req, timeout=max(10, min(timeout_s, 120))) as resp, open(tmp, "wb") as fh:
            while True:
                if _wait_cancel.is_set():
                    raise InterruptedError("cancelled")
                chunk = resp.read(65536)
                if not chunk:
                    break
                fh.write(chunk)
                total += len(chunk)
        os.replace(tmp, real)
    except Exception as exc:                                  # noqa: BLE001
        try:
            if os.path.exists(tmp):
                os.remove(tmp)
        except OSError:
            pass
        return error_result(f"download failed: {exc}", 1)
    rel = os.path.relpath(real, root)
    return format_result(0, f"Downloaded {url} -> {rel} ({total} bytes)", "")


def cmd_install(arg, timeout_s):
    """/install <package...>: runs apk add and waits for completion."""
    packages = [part for part in (arg or "").split() if part]
    if not packages:
        return error_result("/install needs one or more package names, for example: /install build-base python3-dev", 2)
    for name in packages:
        if name.startswith("-") or not re.match(r"^[A-Za-z0-9][A-Za-z0-9.+_-]*$", name):
            return error_result(f"invalid package name: {name}", 2)
    return run_process(["apk", "add", "--no-cache"] + packages, WORKSPACE, base_env(), timeout_s)


def cmd_pip(arg, timeout_s):
    """Runs pip install for <package...> and waits for completion."""
    if EMBEDDED:
        return error_result("/pip needs da_bridge.py running in the iSH app (not the in-app Python bridge).", 127)
    try:
        parts = shlex.split(arg or "")
    except ValueError as exc:
        return error_result(f"could not read the /pip arguments (check your quotes): {exc}", 2)
    if parts and parts[0] == "install":
        parts = parts[1:]
    if not parts:
        return error_result("/pip needs one or more package names, for example: /pip requests", 2)
    pip = shutil.which("pip3") or shutil.which("pip")
    if not pip:
        return error_result("pip is not installed. Install it with: /install py3-pip", 127)
    packages = []
    i = 0
    while i < len(parts):
        token = parts[i]
        if token in ("-U", "--upgrade"):
            packages.append(token)
        elif token in ("-r", "--requirement"):
            if i + 1 >= len(parts):
                return error_result(f"{token} needs a requirements file, for example: /pip -r requirements.txt", 2)
            i += 1
            req = parts[i]
            blocked = protection_error(req)
            if blocked:
                return error_result(blocked, 126)
            root = os.path.realpath(WORKSPACE)
            req_path = req if os.path.isabs(req) else os.path.join(root, req)
            real = os.path.realpath(req_path)
            try:
                inside = os.path.commonpath([root, real]) == root
            except ValueError:
                inside = False
            if not inside:
                return error_result(f"requirements file is outside the workspace: {req}", 126)
            if not os.path.isfile(real):
                return error_result(f"requirements file not found: {req} (looked in {WORKSPACE})", 2)
            packages.extend([token, real])
        elif token.startswith("-") or not re.match(
                r"^[A-Za-z0-9][A-Za-z0-9._+-]*(\[[A-Za-z0-9,._-]+\])?((==|>=|<=|~=|!=|>|<)[A-Za-z0-9.*+!_-]+)?$",
                token):
            return error_result(f"invalid package name: {token}", 2)
        else:
            packages.append(token)
        i += 1
    env = base_env()
    env["PIP_BREAK_SYSTEM_PACKAGES"] = "1"
    return run_process([pip, "install", "--no-cache-dir"] + packages, WORKSPACE, env, timeout_s)


def run_command(cmd, arg, timeout_s):
    cmd = (cmd or "").lower().strip().lstrip("/")
    arg = arg or ""
    if cmd == "wait":
        return cmd_wait(arg, timeout_s)
    if cmd == "download":
        return cmd_download(arg, timeout_s)
    if cmd == "install":
        return cmd_install(arg, timeout_s)
    if cmd == "pip":
        return cmd_pip(arg, timeout_s)
    blocked = protection_error(arg)
    if blocked:
        return error_result(blocked, 126)
    if EMBEDDED:
        if cmd == "py":
            return cmd_py_inprocess(arg, timeout_s)
        return error_result(
            f"/{cmd} is not available in the in-app Python bridge. Only /py and /wait work here. "
            "Use /py to read and write files in the workspace, for example: "
            "/py open('notes.txt', 'w').write('hello') or /py script.py. "
            "/linux, /node, /github, /download, /install and /pip need da_bridge.py running in the iSH app.", 127)
    if cmd == "py":
        return cmd_script("python3", (".py",), arg, timeout_s)
    if cmd == "node":
        return cmd_script("node", (".js", ".mjs", ".cjs"), arg, timeout_s)
    if cmd == "linux":
        return cmd_linux(arg, timeout_s)
    if cmd == "github":
        return cmd_github(arg, timeout_s)
    return error_result(f"unknown command /{cmd}. Valid: /py /node /linux /github /file /compact /wait /download /install /pip", 2)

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

    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 16

    def handle_error(self, request, client_address):
        # A client can vanish when iOS suspends the app. Keep the server alive
        # and log one short line instead of a full traceback.
        print("[bridge] client connection dropped", flush=True)

    def server_bind(self):
        import socketserver
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


class Handler(BaseHTTPRequestHandler):
    server_version = "DABridge/1.0"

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
            self.send_header("Access-Control-Allow-Headers", "Content-Type, X-DA-Agent")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Private-Network", "true")

    def _send(self, status, body, ctype="text/plain; charset=utf-8"):
        data = body.encode("utf-8") if isinstance(body, str) else body
        # The connection can die when iOS suspends the app. Never let a broken
        # pipe stop the HTTP handler thread or print a traceback storm.
        self.close_connection = True
        try:
            self.send_response(status)
            self._cors()
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
            pass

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
        if self.headers.get("X-DA-Agent") != "1":
            return self._send(403, "missing X-DA-Agent header")
        path = self.path.split("?")[0]
        try:
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) or b"{}"
            payload = json.loads(raw)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
            return
        except (ValueError, json.JSONDecodeError):
            return self._send(400, "bad json")

        if path == "/cancel":
            _wait_cancel.set()
            proc = _current["proc"]
            if proc is not None:
                kill_group(proc)
                return self._send(200, "cancelled")
            return self._send(200, "cancelled")

        if path == "/token":
            error = write_token(payload.get("token", ""))
            if error:
                return self._send(500, error)
            token = read_token()
            print(f"[bridge] GitHub token {'updated' if token else 'cleared'}", flush=True)
            return self._send(200, "GitHub token saved." if token else "GitHub token cleared.")

        if path == "/file":
            err = protection_error(payload.get("path", ""))
            if err:
                return self._send(200, json.dumps({"ok": False, "error": err}), "application/json")
            return self._send(200, file_payload(payload.get("path", "")), "application/json")

        if path == "/clear":
            if EMBEDDED:
                previous = _inapp.get("thread")
                if previous is not None and previous.is_alive():
                    return self._send(409, "A /py command is still running. Wait for it to finish first.")
            with _run_lock:
                removed, skipped, err = clear_workspace()
            if err:
                return self._send(500, err)
            print(f"[bridge] cleared {removed} item(s) from {WORKSPACE}; kept {skipped} protected", flush=True)
            extra = f" ({skipped} protected item(s) kept)" if skipped else ""
            return self._send(200, f"Cleared {removed} item(s) from {WORKSPACE}{extra}")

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
    blocked = protection_error(rel)
    if blocked:
        return None, blocked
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
    """Deletes user files inside WORKSPACE only. Never deletes protected core files.
    Returns (removed, skipped, error)."""
    removed = 0
    skipped = 0
    try:
        names = os.listdir(WORKSPACE)
    except OSError as exc:
        return 0, 0, f"could not read the workspace: {exc}"
    root = os.path.realpath(WORKSPACE)
    for name in names:
        if name.lower() in PROTECTED_WORKSPACE_NAMES or "da_bridge" in name.lower():
            skipped += 1
            continue
        path = os.path.join(WORKSPACE, name)
        real = os.path.realpath(path)
        try:
            inside = os.path.commonpath([root, real]) == root
        except ValueError:
            inside = False
        if not inside:
            skipped += 1
            continue
        try:
            if os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path)
            else:
                os.remove(path)
            removed += 1
        except OSError as exc:
            return removed, skipped, f"could not remove {name}: {exc}"
    return removed, skipped, None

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
        print("         Is another da_bridge.py already running? Close it, or change PORT.")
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
    while True:
        try:
            server.serve_forever(poll_interval=0.5)
            break
        except KeyboardInterrupt:
            print("\n[bridge] stopped.")
            break
        except Exception as exc:                              # noqa: BLE001
            # iOS may close the listening socket when the app is suspended.
            # Recreate the listener and keep the bridge alive.
            print(f"[bridge] server error: {exc}; restarting listener…", flush=True)
            try:
                server.server_close()
            except Exception:                                 # noqa: BLE001
                pass
            time.sleep(0.5)
            try:
                server = BridgeHTTPServer((HOST, PORT), Handler)
            except OSError as bind_exc:
                print(f"[bridge] listener restart failed: {bind_exc}", flush=True)
                time.sleep(2)


GIT_IDENTITY_FALLBACK = False

if __name__ == "__main__":
    main()
