#!/usr/bin/env python3
"""awl setup in a terminal: what it asks, what it writes. Usage: tests/setup_tty.py AWL HOME (tests/e2e.sh runs it)

HOME: a folder outside /tmp with a project in p/ and no settings file."""
import http.server
import json
import os
import pty
import select
import stat
import sys
import termios
import threading
import time

AWL, HOME = os.path.realpath(sys.argv[1]), sys.argv[2]
FILE = HOME + "/.config/awl/settings"
KEY = "good-key-31"
failed = 0


def check(name, good, detail=""):
    global failed
    failed += not good
    print("ok   " + name if good else "FAIL %s: %s" % (name, detail), flush=True)


class Models(http.server.BaseHTTPRequestHandler):
    """/open lists models to anyone, any other path to who has the key."""

    def do_GET(self):
        good = self.path.startswith("/open/") or self.headers.get("Authorization") == "Bearer " + KEY
        b = json.dumps({"data": [{"id": "alpha"}, {"id": "be\u001b[2Jta"}, {"id": "gamma"}]}).encode() if good else b""
        self.send_response(200 if good else 401)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Models)
threading.Thread(target=server.serve_forever, daemon=True).start()
PORT = server.server_port
FAR = "http://0.0.0.0:%d" % PORT  # reaches this machine, and is not an address a local server's rules hold for
NONE = "http://127.0.0.1:1"


class Setup:
    def __init__(self, before=(), args=("setup",), **env):
        e = {k: v for k, v in os.environ.items() if not k.startswith("AWL_") and k != "XDG_CONFIG_HOME"}
        e.update(HOME=HOME, PATH=HOME + "/bin:" + e["PATH"], **env)
        self.out, self.at = "", 0
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(HOME + "/p")
            os.execvpe((*before, AWL)[0], [*before, AWL, *args], e)

    def until(self, text, t=20.0):
        end = time.time() + t
        while text not in self.out[self.at:]:
            if time.time() > end or not self.more(end - time.time()):
                raise AssertionError("no %r in %r" % (text, self.out[self.at:]))
        self.at = self.out.index(text, self.at) + len(text)

    def more(self, t):
        if not select.select([self.fd], [], [], max(t, 0))[0]:
            return False
        try:
            b = os.read(self.fd, 65536)
        except OSError:
            return False
        self.out += b.decode("utf-8", "replace")
        return bool(b)

    def answer(self, question, text):
        self.until(question)
        self.until("› ")
        os.write(self.fd, text.encode() + b"\n")

    def echoes(self):
        return bool(termios.tcgetattr(self.fd)[3] & termios.ECHO)

    def end(self):
        while self.more(20):
            pass
        return os.waitstatus_to_exitcode(os.waitpid(self.pid, 0)[1])


def text():
    try:
        with open(FILE) as f:
            return f.read()
    except FileNotFoundError:
        return None


def case(name):
    def run(f):
        try:
            f()
        except AssertionError as e:
            check(name, False, e)
    return run


@case("first time")
def _():
    s = Setup(AWL_URL=NONE)
    s.answer("Its address", FAR)
    s.until("It wants a key")
    s.until("› ")
    hidden = not s.echoes()
    os.write(s.fd, b"wrong-key-77\n")
    s.answer("It refuses that key", KEY)
    s.answer("Model, a number", "3")
    s.answer("Mode (Enter: auto)", "sometimes")
    s.answer("Mode (Enter: auto)", "ask")
    s.until("Write it?")
    before = text()
    os.write(s.fd, b"\n")
    s.until("wins over the file: AWL_URL")
    rc = s.end()
    want = "AWL_URL=%s\nAWL_KEY=%s\nAWL_MODEL=gamma\nAWL_MODE=ask\n" % (FAR, KEY)
    got = text() or ""
    check("a first set-up writes the server, key, model and mode, after the yes", before is None and got.startswith("# ") and got.split("\n", 1)[1] == want, (before, got))
    check("the file is its owner's alone to read", stat.S_IMODE(os.stat(FILE).st_mode) == 0o600, oct(os.stat(FILE).st_mode))
    check("a key does not show, and the terminal is as it was", hidden and s.out.count(KEY) == 0 and "wrong-key" not in s.out, s.out)
    check("a model's name moves nothing on the screen", "\x1b[2J" not in s.out and "be" in s.out, s.out)
    check("the shell's own AWL_URL still wins, and setup says so: exit 1", rc == 1, (rc, s.out[-600:]))


@case("it works")
def _():
    was = text()
    s = Setup()
    s.answer("Change the server, key, model or mode?", "")
    rc = s.end()
    check("a set-up that works: one question, Enter leaves it, exit 0", rc == 0 and text() == was and "with your key" in s.out and "Its address" not in s.out, (rc, s.out))


@case("another server")
def _():
    with open(FILE, "a") as f:
        f.write("# keep this\nAWL_NOTIFY=off\n")
    os.chmod(FILE, 0o644)
    s = Setup()
    s.until("chmod 600 " + FILE)
    s.answer("Change the server", "y")
    s.answer("Its address", FAR + "/open")
    s.answer("Its key", "")
    s.answer("Model, a number", "")
    s.answer("Mode (Enter: ask)", "")
    s.answer("Write it?", "")
    rc = s.end()
    got = text().split("\n", 1)[1]
    check("another server: the old one's key and model go, the other lines stay", rc == 0 and got == "AWL_URL=%s/open\nAWL_MODE=ask\n# keep this\nAWL_NOTIFY=off\n" % FAR, (rc, got, s.out[-900:]))
    check("a file others could read is its owner's alone once written", stat.S_IMODE(os.stat(FILE).st_mode) == 0o600, oct(os.stat(FILE).st_mode))


@case("no")
def _():
    was = text()
    s = Setup()
    s.answer("Change the server", "y")
    s.answer("Its address", NONE)
    s.answer("Keep this address anyway?", "y")
    s.answer("model's name", "delta")
    s.answer("Mode", "")
    s.answer("Write it?", "n")
    s.until("Nothing was written.")
    rc = s.end()
    check("no to the last question writes nothing", rc == 0 and text() == was, (rc, text()))


@case("Ctrl-C")
def _():
    was = text()
    s = Setup()
    s.answer("Change the server", "y")
    s.answer("Its address", FAR)
    s.until("It wants a key")
    s.until("› ")
    for _ in range(100):
        if not s.echoes():
            break
        time.sleep(0.02)
    keep = os.open(os.readlink("/proc/%d/fd/0" % s.pid), os.O_RDWR | os.O_NOCTTY)
    os.write(s.fd, b"\x03")
    rc = os.waitstatus_to_exitcode(os.waitpid(s.pid, 0)[1])
    shown = bool(termios.tcgetattr(keep)[3] & termios.ECHO)
    check("Ctrl-C at the key: the terminal shows typing again, nothing written", rc == 130 and shown and text() == was, (rc, shown))


@case("Ctrl-Z")
def _():
    was = text()
    for sh in ("bash", "sh"):
        s = Setup((sh, "-ic", '"$0" "$@"; echo STOPPED; read x; fg; echo OVER; read x'))
        s.answer("Change the server", "y")
        s.answer("Its address", FAR)
        s.until("It wants a key")
        s.until("› ")
        os.write(s.fd, b"\x1a")
        s.until("STOPPED")
        shown = s.echoes()
        os.write(s.fd, b"\n")
        end = time.time() + 3
        while time.time() < end and s.echoes():
            time.sleep(0.02)
        os.write(s.fd, b"wrong-key-77\n")
        s.until("It refuses that key")
        s.until("› ")
        os.write(s.fd, b"\x03")
        s.until("OVER")
        after = s.echoes()
        os.write(s.fd, b"\n")
        s.end()
        check("Ctrl-Z at the key, from %s: the shell shows typing, and after fg the key does not show" % sh, shown and after and "wrong-key" not in s.out and text() == was, (shown, after, s.out[-400:]))


@case("the shell names another server")
def _():
    with open(FILE, "w") as f:
        f.write("AWL_URL=%s\nAWL_KEY=%s\nAWL_MODEL=gamma\n" % (FAR, KEY))
    s = Setup(AWL_URL=FAR + "/open")
    s.answer("Change the server", "y")
    s.answer("Its address", "")
    s.answer("Its key", "")
    s.answer("Model, a number", "")
    s.answer("Mode", "ask")
    s.until("Write it?")
    said = s.out
    os.write(s.fd, b"n\n")
    s.end()
    check("a key that would go is named before the question", "Taken out of the file: AWL_KEY\r\n" in said and KEY not in said, said[-700:])


@case("a key for the default address")
def _():
    os.remove(FILE)
    s = Setup(AWL_URL=FAR)
    s.answer("Its address", "")
    s.answer("It wants a key", KEY)
    s.answer("Model, a number", "")
    s.answer("Mode", "")
    s.answer("Write it?", "")
    s.end()
    got = (text() or "\n").split("\n", 1)[1]
    check("a key is written with the address it is for", got == "AWL_URL=%s\nAWL_KEY=%s\n" % (FAR, KEY), got)


@case("AWL_SETTINGS=off")
def _():
    s = Setup(AWL_URL=FAR + "/open", AWL_SETTINGS="off")
    rc = s.end()
    check("AWL_SETTINGS=off: setup says that the file is left out, and asks nothing", rc == 0 and "%s is left out (AWL_SETTINGS=off)" % FILE in s.out and "›" not in s.out, (rc, s.out))


@case("the sandbox at the start of the TUI")
def _():
    block = "echo 0 >/proc/sys/user/max_user_namespaces && exec \"$@\""
    said = []
    for before in ([], ["unshare", "-Ur", "sh", "-c", block, "sh"]):
        s = Setup(before, [], AWL_URL=FAR + "/open", AWL_SETTINGS="off", TERM="xterm", AWL_WELCOME="text")
        s.until("Shift-Tab changes mode")
        while s.more(0.7):
            pass
        os.kill(s.pid, 9)
        os.waitpid(s.pid, 0)
        said.append("the sandbox cannot start" in s.out and "awl setup" in s.out)
    check("a sandbox that cannot start is said at the start of the TUI, and one that can is not", said == [False, True], said)


sys.exit(1 if failed else 0)
