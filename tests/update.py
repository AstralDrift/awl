#!/usr/bin/env python3
"""A newer release of awl: the line at the start, `awl update` and /update, with a curl that serves a release from a folder.
Usage: update.py path/to/awl   (tests/e2e.sh runs it)"""
import fcntl
import hashlib
import json
import os
import platform
import pty
import re
import select
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import termios
import time

HERE = os.path.dirname(os.path.abspath(__file__))
AWL = open(sys.argv[1], "rb").read()
OLD = re.search(r'\.version = "([^"]+)"', open(os.path.join(HERE, "..", "build.zig.zon")).read()).group(1)
# As long as the old one: the new release is this awl with another version written in it. It says NEW, and still compares
# releases with OLD, so a check for "nothing newer" names OLD the latest.
NEW = "9" + OLD[1:]
ASSET = "awl-linux-" + platform.machine()
AT = "https://github.com/AstralDrift/awl/releases"
fails = 0

CURL = r"""#!/usr/bin/env python3
import os, shutil, sys
a, here = sys.argv[1:], os.path.dirname(os.path.abspath(__file__))
open(here + "/asked", "a").write(a[-1] + "\n")
if os.path.exists(here + "/offline"): print() if "-w" in a else None; sys.exit(6)
if "-w" in a: print(open(here + "/latest").read()); sys.exit(0)
f, to = here + "/" + a[-1].split("/download/")[1].replace("/", "_"), a[a.index("-o") + 1]
if not os.path.exists(f): sys.exit(22)
if to == "-": sys.stdout.write(open(f).read())
else: open(to, "wb").write(open(f, "rb").read())
"""


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else ": " + str(detail)[-1500:]))
    fails += not cond


class Place:
    """A home with an awl in bin/ and the curl in tools/, which has NEW as the latest release."""

    def __init__(self, new=NEW):
        self.d = os.path.realpath(tempfile.mkdtemp())
        for f in "bin", "tools", "home", "proj":
            os.mkdir(self.at(f))
        self.awl = self.at("bin/awl")
        self.write("bin/awl", AWL, 0o755)
        self.write("tools/curl", CURL.encode(), 0o755)
        self.latest(new)
        self.release(AWL.replace(OLD.encode(), new.encode()), new)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("AWL_", "HERDR_"))}
        self.env.update(HOME=self.at("home"), XDG_STATE_HOME=self.at("state"), XDG_CONFIG_HOME="/nonexistent", XDG_RUNTIME_DIR=self.d, TERM="xterm-256color",
                        AWL_TOOL_DIR=self.at("tools"), AWL_SANDBOX="off", AWL_AGY="off", AWL_WELCOME="text", AWL_NOTIFY="off")

    def at(self, f):
        return os.path.join(self.d, f)

    def write(self, f, data, mode=0o644):
        open(self.at(f), "wb").write(data)
        os.chmod(self.at(f), mode)

    def latest(self, v):
        self.write("tools/latest", (AT + "/tag/v" + v).encode())

    def release(self, data, new=NEW, sums=None):
        self.write("tools/v%s_%s" % (new, ASSET), data)
        self.write("tools/v%s_SHA256SUMS" % new, ("%s  %s\n" % (sums or hashlib.sha256(data).hexdigest(), ASSET)).encode())

    def asked(self):
        try:
            return open(self.at("tools/asked")).read().split()
        except OSError:
            return []

    def update(self, **more):
        p = subprocess.run([self.awl, "update"], env=dict(self.env, **more), cwd=self.at("proj"), capture_output=True, text=True, timeout=60)
        return p.returncode, p.stdout + p.stderr

    def same(self):
        return open(self.awl, "rb").read() == AWL and os.listdir(self.at("bin")) == ["awl"]

    def version(self):
        return subprocess.run([self.awl, "--version"], capture_output=True, text=True).stdout.split()[1]


def wait(what, t=10.0):
    end = time.time() + t
    while not what() and time.time() < end:
        time.sleep(0.05)


class Term:
    def __init__(self, p, url, *args, **more):
        self.out = b""
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(p.at("proj"))
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 110, 0, 0))
            os.execve(p.awl, [p.awl, *args], dict(p.env, AWL_URL=url, **more))
        self.until("\u203a ")

    def text(self):
        return re.sub(r"\x1b\[[0-9;?<>=]*[A-Za-z]", "", self.out.decode("utf-8", "replace"))

    def until(self, pat, t=10.0):
        end = time.time() + t
        while pat not in self.text() and time.time() < end:
            if select.select([self.fd], [], [], 0.05)[0]:
                try:
                    self.out += os.read(self.fd, 65536)
                except OSError:
                    break
        return pat in self.text()

    def say(self, line, pat, t=10.0):
        self.out = b""
        os.write(self.fd, line.encode())
        self.until("\0", 0.3)
        os.write(self.fd, b"\r")
        return self.until(pat, t)

    def end(self):
        self.until("\0", 0.2)
        os.write(self.fd, b"/quit\r")
        self.until("\0", 1.0)
        for _ in range(100):
            if os.waitpid(self.pid, os.WNOHANG)[0]:
                return
            time.sleep(0.05)
        os.kill(self.pid, 9)
        os.waitpid(self.pid, 0)


def command():
    p = Place()
    rc, said = p.update()
    check("awl update: the latest release is in place, a program, and says both versions", rc == 0 and p.version() == NEW and OLD in said and NEW in said
          and stat.S_IMODE(os.stat(p.awl).st_mode) == 0o755 and os.listdir(p.at("bin")) == ["awl"], (rc, said, os.listdir(p.at("bin"))))
    p.latest(OLD)
    rc, said = p.update()
    check("awl update: nothing newer: says so, downloads nothing, exit 0", rc == 0 and "is the latest release" in said and p.asked()[-1].endswith("/latest"), (rc, said, p.asked()))

    p = Place()
    p.release(AWL.replace(OLD.encode(), NEW.encode()), sums="0" * 64)
    rc, said = p.update()
    check("awl update: a download with another checksum is thrown away", rc == 1 and "does not match" in said and p.same(), (rc, said))
    p.release(b"#!/bin/sh\nexit 1\n")
    rc, said = p.update()
    check("awl update: a program that does not start is thrown away", rc == 1 and "does not start" in said and p.same(), (rc, said))
    p.release(AWL)
    rc, said = p.update()
    check("awl update: a program of another version than the release's is thrown away", rc == 1 and p.same(), (rc, said))
    os.unlink(p.at("tools/v%s_%s" % (NEW, ASSET)))
    rc, said = p.update()
    check("awl update: a download that fails leaves awl as it was", rc == 1 and "could not be downloaded" in said and p.same(), (rc, said))
    p.write("tools/latest", b"https://login.example/portal")
    rc, said = p.update()
    check("awl update: another site's answer is no release", rc == 1 and "did not say" in said and p.same(), (rc, said))
    p.latest("0.0.1")
    rc, said = p.update()
    check("awl update: never back to an older release", rc == 0 and "is the latest release" in said and p.same(), (rc, said))

    if os.getuid() != 0:
        p = Place()
        os.chmod(p.at("bin"), 0o555)
        rc, said = p.update()
        os.chmod(p.at("bin"), 0o755)
        check("awl update: an awl that is not the user's to replace: the command for who looks after the machine, nothing downloaded",
              rc == 1 and "sudo " + p.awl + " update" in said and p.same() and len(p.asked()) == 1, (rc, said, p.asked()))


def at_start(url):
    p = Place()
    row = "awl " + NEW + " is out"
    t = Term(p, url)
    first = t.text()
    known = p.at("state/awl/sessions/.latest-release")
    wait(lambda: os.path.exists(known) and NEW in open(known).read())
    t.end()
    t = Term(p, url)
    second = t.text()
    t.end()
    check("a newer release: awl asks in the background, and the next start says so under its name",
          row not in first and row + " · /update" in second and second.index("awl " + OLD) < second.index(row), (first, second))
    check("... it asks once a day, and downloads nothing", p.asked() == [AT + "/latest"], p.asked())
    t = Term(p, url, AWL_WELCOME="off")
    check("... also with AWL_WELCOME=off", row in t.text(), t.text())
    t.end()
    t = Term(p, url, AWL_UPDATES="off")
    check("AWL_UPDATES=off: no line", row not in t.text(), t.text())
    t.end()
    os.utime(known, (time.time() - 2 * 86400,) * 2)
    open(p.at("tools/offline"), "w").close()
    t = Term(p, url)
    wait(lambda: len(p.asked()) == 2)
    t.end()
    t = Term(p, url)
    check("offline: what was known stays, and awl does not ask again that day", row in t.text() and len(p.asked()) == 2, (t.text(), p.asked()))
    t.end()

    p = Place()
    t = Term(p, url, AWL_UPDATES="off")
    other = Place()
    t2 = Term(other, url)
    wait(other.asked)
    t2.end()
    t.end()
    check("AWL_UPDATES=off: awl asks nobody", not p.asked(), p.asked())
    p.write("state/awl/sessions/.latest-release", (AT + "/tag/v9.9.9\x1b]0;x\x07\n" + AT + "/tag/v9.9\n").encode())
    t = Term(p, url)
    check("a file that holds anything but a version shows nothing", "is out" not in t.text(), t.text())
    t.end()


def in_awl(url):
    p = Place()
    t = Term(p, url, AWL_MODE="auto")
    t.say("remember the owl", "FIRST REPLY")
    t.say("/mode plan", " · Plan")
    t.until("\0", 0.3)
    pid = t.pid
    ok = t.say("/update", "resumed ", 20)
    t.until("\u203a ", 5)
    t.until("\0", 0.5)
    seen = t.text()
    check("/update: the new awl runs in this terminal, in the same conversation and mode",
          ok and "awl " + NEW in seen and "remember the owl" in seen and re.search(r"(?i)plan", seen[seen.index("resumed "):]) and os.readlink("/proc/%d/exe" % pid) == p.awl, seen)
    t.say("and now", "SECOND REPLY")
    sent = [json.loads(line) for line in open(LOG)][-1]["messages"]
    check("... and the model has what was said before", any("remember the owl" in str(m["content"]) for m in sent) and any("FIRST REPLY" in str(m["content"]) for m in sent), sent)
    p.latest(OLD)
    ok = t.say("/update", "is the latest release")
    check("/update with nothing newer: says so and goes on", ok and t.say("still there", "THIRD REPLY"), t.text())
    t.end()

    p = Place()
    t = Term(p, url)
    ok = t.say("/update", "awl " + NEW + " ", 20)
    t.until("\0", 1.0)
    check("/update before anything was said: a new awl, no error", ok and p.version() == NEW and "/help for commands" in t.text() and os.readlink("/proc/%d/exe" % t.pid) == p.awl, t.text())
    t.end()

    p = Place()
    p.release(AWL, sums="0" * 64)
    t = Term(p, url)
    ok = t.say("/update", "does not match")
    check("/update that fails: says why, and this awl goes on", ok and p.same() and t.say("/help", "/update"), t.text())
    t.end()


work = tempfile.mkdtemp()
LOG = os.path.join(work, "log")
script = os.path.join(work, "s.json")
json.dump([{"content": "FIRST REPLY"}, {"content": "SECOND REPLY"}, {"content": "THIRD REPLY"}], open(script, "w"))
srv = subprocess.Popen([sys.executable, os.path.join(HERE, "fake_sse.py"), script, "--log", LOG], stdout=subprocess.PIPE)
try:
    URL = "http://127.0.0.1:" + srv.stdout.readline().decode().strip()
    command()
    in_awl(URL)
    at_start(URL)
finally:
    srv.kill()
    shutil.rmtree(work, ignore_errors=True)
print("update: " + ("all passed" if not fails else "%d failed" % fails))
sys.exit(1 if fails else 0)
