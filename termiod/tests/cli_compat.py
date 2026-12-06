#!/usr/bin/env python3
"""Contract harness: the Rust `termio` client against `scripts/termio`.

The frozen contract is what a script or an agent can depend on: the request
bytes the client puts on the wire, the reply it renders on stdout, and its exit
code. Those three are diffed against the shell client, and any divergence fails
the run.

Help text and error wording are deliberately NOT diffed. The Rust client parses
argv with clap, so it renders clap's help and clap's parse errors, and it exits
2 on a usage error where the shell client exited 1. That divergence is the
point: the shell client matched exact flag strings in a `case`, so it swallowed
any unrecognized `--flag` into the payload and never understood `--flag=value`.
Freezing its stderr would freeze those defects. Usage errors are instead
asserted on the property that matters — a non-zero exit, and nothing sent to
the app.

The mock lives under a short /private/tmp home because AF_UNIX paths cap at
104 bytes, and /private/tmp (not /tmp) keeps $PWD logical-path semantics
identical between sh and the Rust client.
"""

import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(REPO, "scripts", "termio")
RUST = os.environ.get(
    "TERMIO_CLI_TEST_BIN",
    os.path.join(REPO, "termiod", "target", "debug", "termio"),
)

HOME = f"/private/tmp/termio-compat-{os.getpid()}"
SOCK_DIR = os.path.join(HOME, "Library/Application Support/termio")
SOCK = os.path.join(SOCK_DIR, "app.sock")
# The name the app bound before it was named for its binder. Both clients fall back
# to it so a checkout CLI can drive an older app; they must agree on when.
LEGACY_SOCK = os.path.join(SOCK_DIR, "session-control.sock")

failures = []
passes = 0


def check(name, condition, detail=""):
    global passes
    if condition:
        passes += 1
        print(f"  [PASS] {name}")
    else:
        failures.append(name)
        print(f"  [FAIL] {name}\n{detail}")


class MockApp:
    """One listener; each connection reads a request, replies from a queue."""

    def __init__(self, replies, hold=False):
        os.makedirs(SOCK_DIR, exist_ok=True)
        if os.path.exists(SOCK):
            os.unlink(SOCK)
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(SOCK)
        self.server.listen(8)
        self.replies = list(replies)
        self.hold = hold
        self.requests = []
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while True:
            try:
                connection, _ = self.server.accept()
            except OSError:
                return
            connection.settimeout(3)
            data = b""
            while True:
                if data:
                    try:
                        json.loads(data)
                        break
                    except ValueError:
                        pass
                try:
                    chunk = connection.recv(65536)
                except socket.timeout:
                    break
                if not chunk:
                    break
                data += chunk
            self.requests.append(data)
            if self.hold:
                time.sleep(3)
                connection.close()
                continue
            reply = self.replies.pop(0) if self.replies else b'{"ok":true}'
            try:
                connection.sendall(reply)
            except OSError:
                pass
            connection.close()

    def close(self):
        self.server.close()
        if os.path.exists(SOCK):
            os.unlink(SOCK)


def run(client, args, env_extra=None):
    env = {
        "HOME": HOME,
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "PWD": HOME,
        "TERMIO_TAB": "tab_01h2xcejqtf2nbrexx3vqjhp41",
        # A dead daemon socket: the Rust client answers `read` from a local
        # daemon when one owns the target, and this harness diffs the
        # app-socket halves — so pin the daemon side to a path nothing serves
        # for both clients alike.
        "TERMIOD_SOCK": os.path.join(HOME, "no-daemon.sock"),
    }
    if env_extra:
        env.update(env_extra)
    # stdin is closed, as an agent closes a hook's: `agent report --transcript`
    # reads its payload from stdin to EOF, and an inherited open pipe would
    # never end.
    completed = subprocess.run(
        [client] + args, env=env, cwd=HOME, capture_output=True, text=True, timeout=30,
        stdin=subprocess.DEVNULL,
    )
    return completed.returncode, completed.stdout, completed.stderr


def compare(name, args, replies=None, env_extra=None, hold=False, no_server=False,
            expect_script=None):
    """Run both clients; diff request bytes, stdout, and exit code.

    stderr is the Rust client's own — see the module docstring.
    """
    surfaces = []
    # `expect_script` spells the same command the way the shell client had to be
    # told it, so a form only the Rust client accepts is still held to the same
    # wire bytes.
    for client, client_args in ((SCRIPT, expect_script or args), (RUST, args)):
        mock = None if no_server else MockApp(replies or [b'{"ok":true}'], hold=hold)
        code, out, err = run(client, client_args, env_extra)
        requests = [] if mock is None else list(mock.requests)
        if mock:
            mock.close()
        surfaces.append((code, out, err, requests))
    (s_code, s_out, s_err, s_req), (r_code, r_out, r_err, r_req) = surfaces
    detail = (
        f"    exit: script={s_code} rust={r_code}\n"
        f"    stdout: script={s_out!r}\n            rust={r_out!r}\n"
        f"    stderr: script={s_err!r}\n            rust={r_err!r}\n"
        f"    requests: script={s_req!r}\n              rust={r_req!r}"
    )
    check(
        name,
        (s_code, s_out, s_req) == (r_code, r_out, r_req),
        detail,
    )


def rejects(name, args, env_extra=None):
    """The Rust client refuses this itself: non-zero exit, nothing on the wire.

    The exact code and wording are clap's, not the shell client's; what the
    contract needs is that a malformed command never reaches the app.
    """
    mock = MockApp([b'{"ok":true}'])
    code, out, err = run(RUST, args, env_extra)
    requests = list(mock.requests)
    mock.close()
    check(
        name,
        code != 0 and out == "" and requests == [],
        f"    exit={code} stdout={out!r} stderr={err!r} requests={requests!r}",
    )


def diagnoses(name, args, needle):
    """With no app running at all, argv is still diagnosed first.

    The socket check happens only once the command is known to be well formed,
    so a malformed one reports itself rather than reporting that the app is
    down.
    """
    if os.path.exists(SOCK):
        os.unlink(SOCK)
    code, out, err = run(RUST, args)
    check(
        name,
        code != 0 and needle in err,
        f"    exit={code} needle={needle!r} stderr={err!r}",
    )


def helps(name, args, needle, usage=None):
    """`--help` reaches stdout, exits 0, and still carries the verb's prose.

    `usage` additionally pins the rendered usage line. The prose alone is too
    weak a check on its own: it would still pass if the verb lost its arguments
    or its name, which is the one part of help a caller actually copies.
    """
    code, out, err = run(RUST, args)
    ok = code == 0 and needle in out and err == ""
    if usage is not None:
        ok = ok and usage in out
    check(
        name,
        ok,
        f"    exit={code} needle={needle!r} usage={usage!r} stdout={out!r} stderr={err!r}",
    )


def main():
    shutil.rmtree(HOME, ignore_errors=True)
    os.makedirs(SOCK_DIR)
    if not os.path.exists(RUST):
        print(f"missing rust client at {RUST}; cargo build first", file=sys.stderr)
        return 2

    ok = b'{"ok":true,"schema_version":1,"sessions":[]}'
    err = b'{"error":"no_scope","message":"Couldn\xe2\x80\x99t tell.","ok":false,"schema_version":1}'

    print("== requests and replies ==")
    compare("list text", ["tab", "list"], [ok])
    compare("list json", ["tab", "list", "--json"], [ok])
    compare("list default op", ["tab"], [ok])
    compare("error reply exits 1", ["tab", "list", "--json"], [err])
    compare("text error prefix exits 1", ["tab", "list"], [b"error: nope\n"])
    compare("send to target", ["tab", "send", "8de0b387", "hello", "world"], [ok])
    compare("send full link", ["tab", "send", "termio:tab_01h2xcejqtf2nbrexx3vqjhp41", "hi"], [ok])
    compare("send tab id prefix", ["tab", "send", "tab_01h2xcej", "hi"], [ok])
    compare("send no-enter with key", ["tab", "send", "8de0b387", "t", "--no-enter", "--key", "escape", "--key", "enter"], [ok])
    compare("send no target aliases spawn", ["tab", "send", "fix", "the", "build"], [ok])
    compare("send 7-hex token is text", ["tab", "send", "deadbee", "tail"], [ok])
    compare("answer", ["tab", "answer", "8de0b387", "yes"], [ok])
    compare("spawn with placement", ["tab", "spawn", "fix it", "--agent", "codex", "--direction", "down", "--ratio", "0.25"], [ok])
    compare("run", ["tab", "run", "pnpm dev", "--direction", "right"], [ok])
    compare("read with lines", ["tab", "read", "8de0b387", "--lines", "12"], [ok])
    compare("focus", ["tab", "focus", "8de0b387"], [ok])
    compare("close two targets", ["tab", "close", "8de0b387", "deadbeef"], [ok, ok])
    compare("close second fails", ["tab", "close", "8de0b387", "deadbeef"], [ok, err])
    compare("notify", ["notify", "tests", "passed"], [ok])
    compare("trailing newline eaten", ["tab", "spawn", "hello\n"], [ok])
    compare("interior newline survives", ["tab", "spawn", "a\nb"], [ok])
    compare("two trailing newlines keep one", ["tab", "spawn", "a\n\n"], [ok])
    compare("close splits one argument", ["tab", "close", "one two"], [ok, ok])
    compare("close whitespace-only argument", ["tab", "close", "  "], [ok])
    compare("send text then address is all text", ["tab", "send", "fix", "8de0b387aa", "please"], [ok])
    compare("json after positionals", ["tab", "send", "8de0b387", "hi", "--json"], [ok])
    compare("ok-false inside text reply", ["tab", "list"], [b'something "ok":false something\n'])
    compare("notify with title", ["notify", "--title", "ci", "done", "--json"], [ok])

    print("== --wait ==")
    waited = b'{"ok":true,"status":"done","timed_out":false}'
    timed = b'{"ok":true,"status":"working","timed_out":true}'
    compare("wait settled", ["tab", "send", "8de0b387", "go", "--wait", "--timeout", "5000", "--json"], [waited])
    compare("wait timeout exits 3 json", ["tab", "send", "8de0b387", "go", "--wait", "--timeout", "5000", "--json"], [timed])
    compare("wait timeout exits 3 text", ["tab", "spawn", "go", "--wait"], [b"working \xe2\x80\x94 timed out after 300s\ndetail\n"])
    compare("wait timeout marker on later line", ["tab", "spawn", "go", "--wait"], [b"working\nlater \xe2\x80\x94 timed out\n"])

    print("== watch ==")
    stream = b'{"snapshot":true,"session":"a"}\n{"session":"a","status":"done"}\n'
    compare("watch stream then eof", ["tab", "watch", "--json"], [stream])
    compare("watch error first line", ["tab", "watch"], [b'error: control disabled\n'])
    compare("watch no-snapshot state filter", ["tab", "watch", "--state", "done,stalled", "--no-snapshot", "--json"], [stream])
    compare("watch unterminated final line", ["tab", "watch", "--json"], [b'{"snapshot":true}\n{"session":"a","status":"done"}'])
    compare("watch unterminated first line", ["tab", "watch", "--json"], [b'{"snapshot":true}'])

    print("== validation: refused before the app hears about it ==")
    for name, args in [
        ("spawn empty", ["tab", "spawn"]),
        ("spawn terminal refused", ["tab", "spawn", "x", "--agent", "terminal"]),
        ("spawn Shell refused", ["tab", "spawn", "x", "--agent", "Shell"]),
        ("run empty", ["tab", "run"]),
        ("send empty", ["tab", "send"]),
        ("read no target", ["tab", "read"]),
        ("answer no target", ["tab", "answer"]),
        ("focus no target", ["tab", "focus"]),
        ("close no target", ["tab", "close"]),
        ("ratio bare5", ["tab", "spawn", "x", "--ratio", ".5"]),
        ("ratio trailing dot", ["tab", "spawn", "x", "--ratio", "0."]),
        ("ratio percent", ["tab", "spawn", "x", "--ratio", "50%"]),
        ("direction bad", ["tab", "spawn", "x", "--direction", "left"]),
        ("timeout not ms", ["tab", "send", "8de0b387", "x", "--timeout", "5s"]),
        ("timeout leading plus", ["tab", "send", "8de0b387", "x", "--timeout", "+5"]),
        ("timeout negative", ["tab", "send", "8de0b387", "x", "--timeout", "-5"]),
        ("lines not number", ["tab", "read", "8de0b387", "--lines", "two"]),
        ("wait on list", ["tab", "list", "--wait"]),
        ("placement on send", ["tab", "send", "8de0b387", "x", "--direction", "down"]),
        ("no-enter on spawn", ["tab", "spawn", "x", "--no-enter"]),
        ("no-enter without target", ["tab", "send", "x", "--no-enter"]),
        ("key without target", ["tab", "send", "x", "--key", "escape"]),
        ("key missing value", ["tab", "send", "8de0b387", "--key"]),
        ("agent missing value", ["tab", "spawn", "x", "--agent"]),
        ("state missing value", ["tab", "watch", "--state"]),
        ("title missing value", ["notify", "--title"]),
        ("notify empty", ["notify"]),
        ("unknown tab cmd", ["tab", "bogus"]),
        # The two defects this port exists to close: the shell client swallowed
        # both into the payload and exited 0.
        ("unknown flag refused", ["tab", "spawn", "hi", "--agnet", "codex"]),
        ("unknown flag on notify", ["notify", "hi", "--bogus"]),
        ("unknown flag on read", ["tab", "read", "8de0b387", "--bogus"]),
    ]:
        rejects(name, args)

    print("== parsing shapes the shell client never had ==")
    compare("eq-form flag", ["tab", "read", "8de0b387", "--lines=12"], [ok],
            expect_script=["tab", "read", "8de0b387", "--lines", "12"])
    compare("eq-form on spawn", ["tab", "spawn", "x", "--agent=codex"], [ok],
            expect_script=["tab", "spawn", "x", "--agent", "codex"])
    # A payload that genuinely starts with `--` stays expressible after `--`.
    compare("dash-dash payload", ["tab", "send", "8de0b387", "--", "--force"], [ok],
            expect_script=["tab", "send", "8de0b387", "--force"])

    print("== error taxonomy ==")
    # `focus` is a verb only the app answers. `list` with no app lists the
    # daemon's sessions instead (tests/session_routing.rs), so the socket
    # errors are held on `focus`.
    compare("no socket at all", ["tab", "focus", "8de0b387"], no_server=True)
    # Reversed from the shell client on purpose: argv is now diagnosed before
    # the app is contacted, so a malformed flag reports itself rather than
    # reporting that the app is down.
    rejects("flag validation before socket error", ["tab", "spawn", "x", "--ratio", "bad"])
    diagnoses("parse error beats socket error", ["tab", "spawn", "x", "--ratio", "bad"],
              "invalid value")
    diagnoses("spawn/run split beats socket error", ["tab", "spawn", "x", "--agent", "terminal"],
              "spawn starts agents")
    diagnoses("no-enter target beats socket error", ["tab", "send", "x", "--no-enter"],
              "needs a tab to send to")
    diagnoses("key target beats socket error", ["tab", "send", "x", "--key", "escape"],
              "needs a tab to press it in")
    compare("notify no socket", ["notify", "hi"], no_server=True)
    # A plain file where the socket should be: the -S pre-check refuses.
    with open(SOCK, "w") as handle:
        handle.write("")
    compare("socket is a plain file", ["tab", "focus", "8de0b387"], no_server=True)
    os.unlink(SOCK)
    # An app older than the socket rename: both clients fall back to the name it
    # binds, and both must name the same path when what sits there is not a socket.
    legacy = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    legacy.bind(LEGACY_SOCK)
    legacy.close()
    compare("falls back to the pre-rename socket", ["tab", "focus", "8de0b387"], no_server=True)
    os.unlink(LEGACY_SOCK)
    with open(LEGACY_SOCK, "w") as handle:
        handle.write("")
    compare("pre-rename plain file is not an older app", ["tab", "focus", "8de0b387"],
            no_server=True)
    os.unlink(LEGACY_SOCK)
    # A socket file whose listener is gone: connect refused.
    stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    stale.bind(SOCK)
    stale.close()
    compare("stale socket refused", ["tab", "focus", "8de0b387"], no_server=True)
    os.unlink(SOCK)
    compare(
        "silent app times out",
        ["tab", "list"],
        hold=True,
        env_extra={"TERMIO_CLI_TIMEOUT": "1"},
    )

    print("== agent report ==")
    compare("report outside session", ["agent", "report", "done"], no_server=True)
    compare("report outside session reply", ["agent", "report", "done", "--reply"], no_server=True)
    rejects("report no state", ["agent", "report"])
    rejects("report unknown flag", ["agent", "report", "done", "--bogus"])
    rejects("report unknown state", ["agent", "report", "sleeping"])
    rejects("unknown agent cmd", ["agent", "bogus"])
    # Inside a session the report goes to the daemon in-process. A value with a
    # space stays one argv item — the shell client expanded its flag string
    # unquoted and split it — and `--reply` prints `{}` even when nothing
    # answers, because Cursor reads the hook's stdout as its reply.
    code, out, err = run(
        RUST,
        ["agent", "report", "working", "--transcript", "--tool-from", "tool name", "--reply"],
        {"TERMIOD_SESSION_ID": "S1", "TERMIOD_BIN": "/nonexistent/termiod"},
    )
    check(
        "report in a session parses and replies",
        code != 2 and out == "{}",
        f"    exit={code} out={out!r} stderr={err!r}",
    )

    print("== daemon verbs ==")
    # Everything but `serve` is the client's; each verb's usage names it.
    for name, args, usage in [
        ("server --host help", ["server", "-H", "box", "deploy", "--help"], "Usage: termio server deploy"),
        ("server tailscale help", ["server", "tailscale", "--help"], "Usage: termio server tailscale"),
        ("version json help", ["version", "--help"], "--json"),
        ("completion help", ["completion", "--help"], "Usage: termio completion"),
        ("pair help", ["pair", "--help"], "Usage: termio pair"),
        ("server help", ["server", "--help"], "Usage: termio server"),
        ("server logs help", ["server", "logs", "--help"], "Usage: termio server logs"),
        ("agent install help", ["agent", "install", "--help"], "Usage: termio agent install"),
    ]:
        code, out, err = run(RUST, args)
        check(name, code == 0 and usage in out, f"    exit={code} out={out[:200]!r} stderr={err!r}")

    print("== help ==")
    # The per-verb help is this client's own; the frame around it (Usage,
    # Options) is clap's. Assert one phrase of the prose and the usage line.
    for name, args, needle, usage in [
        ("usage", ["--help"], "tab", "Usage: termio"),
        ("usage via help", ["help"], "tab", "Usage: termio"),
        ("tab usage", ["tab", "--help"], "spawn", "Usage: termio tab"),
        ("list help", ["tab", "list", "--help"], "--all lists every terminal",
         "Usage: termio tab list"),
        ("watch help", ["tab", "watch", "--help"], "no repository change",
         "Usage: termio tab watch"),
        ("spawn help", ["tab", "spawn", "--help"], "prompt_undelivered",
         "Usage: termio tab spawn"),
        ("run help", ["tab", "run", "--help"], "A plain command has no transcript",
         "Usage: termio tab run"),
        ("create help", ["tab", "create", "--help"], "no app window shows",
         "Usage: termio tab create"),
        ("attach help", ["tab", "attach", "--help"], "Detach with Ctrl-\\",
         "Usage: termio tab attach"),
        ("send help", ["tab", "send", "--help"], "Option and Command",
         "Usage: termio tab send"),
        ("answer help", ["tab", "answer", "--help"], "Option and Command",
         "Usage: termio tab answer"),
        ("read help", ["tab", "read", "--help"], "without the scrollback",
         "Usage: termio tab read [OPTIONS] <TAB>"),
        ("close help", ["tab", "close", "--help"], "its own attempt and",
         "Usage: termio tab close [OPTIONS] <TAB>..."),
        ("focus help", ["tab", "focus", "--help"], "bring Termio to the front",
         "Usage: termio tab focus [OPTIONS] <TAB>"),
        ("notify help", ["notify", "--help"], "need a decision",
         "Usage: termio notify"),
        ("version flag names the channel", ["--version"], "(release)", None),
    ]:
        helps(name, args, needle, usage)

    print("== open ==")
    compare("not a directory", ["/nonexistent-dir"], no_server=True)
    compare("open not a directory", ["open", "/nonexistent-dir"], no_server=True)

    shutil.rmtree(HOME, ignore_errors=True)
    print()
    if failures:
        print(f"{passes} passed, {len(failures)} FAILED: {failures}")
        return 1
    print(f"ALL {passes} CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
