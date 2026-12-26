#!/usr/bin/env python3
"""Keystroke-to-echo latency of the awl TUI in a pty, against fake_sse.py.
Usage: typing_lag.py path/to/awl [--keys N] [--check]
Types N single keys (one byte, then wait for it on the screen) in each case, all cases at the same time:
  idle    at the prompt, nothing running
  paste   the same behind a pasted text of 1 MB
  stream  while a reply streams, after a message was queued (type-ahead)
  think   the same while the model streams reasoning
  tool    while a tool (a long sleep) runs
  bg      at the prompt after /bg started a background agent (its model streams)
Prints p50/p99 ms and bytes written per key. --check fails when a busy case's p99 is more than
3x idle's p99 + 30 ms, a margin a loaded CI machine stays within and a 200 ms key poll does not."""
import json
import multiprocessing
import os
import pty
import random
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import fcntl

AWL = os.path.abspath(sys.argv[1])
HERE = os.path.dirname(os.path.abspath(__file__))
KEYS = int(sys.argv[sys.argv.index("--keys") + 1]) if "--keys" in sys.argv else 100
CHECK = "--check" in sys.argv
ANSI = re.compile(rb"\x1b\[[0-9;?<>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[()][0-9A-Za-z]|\x1b[=>78]")
# the key typed: an uppercase Q, which nothing streamed contains (escape codes are stripped first)
KEY = b"Q"
# paragraphs of ~340 bytes, so most keys land mid-line; at 4 bytes per 20 ms event it outlasts KEYS keys
# that each time out (2 s), so no key is measured after the reply ended
LONG = "\n".join([" ".join(["lorem ipsum dolor sit amet, consectetur adipiscing elit"] * 6)] * (KEYS * 2 + 10))


class Run:
    def __init__(self, script, extra):
        self.w = tempfile.mkdtemp()
        sp = os.path.join(self.w, "s.json")
        json.dump(script, open(sp, "w"))
        self.srv = subprocess.Popen([sys.executable, os.path.join(HERE, "fake_sse.py"), sp], stdout=subprocess.PIPE)
        port = self.srv.stdout.readline().decode().strip()
        env = {k: v for k, v in os.environ.items() if k != "NO_COLOR"}
        env.update(AWL_URL=f"http://127.0.0.1:{port}", XDG_STATE_HOME=os.path.join(self.w, "state"), TERM="xterm-256color", **extra)
        if not env.get("AWL_TOOL_DIR"):  # no real desktop notification: a notify-send that does nothing
            os.makedirs(os.path.join(self.w, "fakebin"))
            open(os.path.join(self.w, "fakebin", "notify-send"), "w").write("#!/bin/sh\n")
            os.chmod(os.path.join(self.w, "fakebin", "notify-send"), 0o755)
            env["AWL_TOOL_DIR"] = os.path.join(self.w, "fakebin")
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(self.w)
            os.execve(AWL, [AWL], env)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        self.buf = b""

    def read(self, timeout):
        r, _, _ = select.select([self.fd], [], [], timeout)
        if not r:
            return b""
        try:
            d = os.read(self.fd, 1 << 16)
        except OSError:
            return b""
        self.buf += d
        return d

    def until(self, pat, timeout=5.0):
        end = time.time() + timeout
        while pat not in self.buf:
            left = end - time.time()
            if left <= 0:
                return False
            self.read(left)
        return True

    def send(self, s):
        os.write(self.fd, s)

    def drain(self, quiet=0.15, cap=1.0):
        """Read until the output is quiet for `quiet` s, or for `cap` s at most (a stream never goes quiet)."""
        end = time.time() + cap
        while time.time() < end and self.read(min(quiet, max(0, end - time.time()))):
            pass

    def keys(self, n):
        """Latency (ms) and bytes written for each of n keys. Each key is erased again (and the screen
        left to settle past a 200 ms tick) before the next: a redraw of the draft then never shows an
        older Q, and any Q after the send is this key's echo."""
        lat, sizes = [], []
        for _ in range(n + 1):
            self.drain(0.03, 0.03)
            got, t0 = b"", time.perf_counter()
            self.send(KEY)
            while KEY not in ANSI.sub(b"", got):
                if time.perf_counter() - t0 > 2:
                    break
                got += self.read(2)
            lat.append((time.perf_counter() - t0) * 1000)
            end = time.perf_counter() + 0.03
            while time.perf_counter() < end:  # the rest of the frame
                got += self.read(max(0, end - time.perf_counter()))
            sizes.append(len(got))
            self.send(b"\x7f")
            t = random.uniform(0.25, 0.45)  # past a 200 ms tick, at a random phase to it
            self.drain(t, t)
        return lat[1:], sizes[1:]  # the first key warms up (pages, caches): ~20 ms on its own

    def close(self):
        self.send(b"\x03")  # Ctrl-C: a running tool's process group is killed with it
        self.drain(0.3, 1)
        os.kill(self.pid, signal.SIGKILL)
        os.waitpid(self.pid, 0)
        self.srv.kill()
        self.srv.wait()
        # a /bg agent is a child of awl in its own session: stop it by the pid its status file names
        for root, _, files in os.walk(os.path.join(self.w, "state")):
            for f in files:
                if f.endswith(".live"):
                    try:
                        os.kill(int(json.load(open(os.path.join(root, f))).get("pid", 0)) or -1 << 30, signal.SIGKILL)
                    except (OSError, ValueError, OverflowError):
                        pass


def pct(xs, p):
    s = sorted(xs)
    return s[min(len(s) - 1, int(len(s) * p / 100))]


def case(name, script, setup, **extra):
    r = Run(script, extra)
    try:
        if not r.until(b"\xe2\x80\xba ", 5):  # the prompt
            return name, None
        if not setup(r):
            print(f"{name}: setup failed: {ANSI.sub(b'', r.buf[-300:])!r}")
            return name, None
        lat, sizes = r.keys(KEYS)
        print(f"{name:7s} p10 {pct(lat, 10):6.1f}  p50 {pct(lat, 50):6.1f} ms  p99 {pct(lat, 99):6.1f} ms  max {max(lat):6.1f} ms  bytes/key p50 {pct(sizes, 50)}")
        if os.environ.get("LAG_RAW"):
            print(" ".join("%.0f" % x for x in lat))
        return name, lat
    finally:
        r.close()


def idle(r):
    return True


def paste(r):
    left = b"\x1b[200~" + b"a line of a long paste\r" * 45000 + b"\x1b[201~"
    while left:
        left = left[os.write(r.fd, left[:4096]):]
    r.drain(0.5, 5)
    return b"45,000 lines" in r.buf


def stream(r):
    r.send(b"go\r")
    if not r.until(b"lorem", 5):
        return False
    r.send(b"queued one\r")
    r.until(b"1 queued", 3)
    return True


def think(r):
    r.send(b"go\r")
    if not r.until(b"thinking ", 5):  # the reasoning streams
        return False
    r.send(b"queued one\r")
    return r.until(b"1 queued", 3)


def tool(r):
    r.send(b"go\r")
    return r.until(b"sleep 90", 5)


def bg(r):
    r.send(b"/bg do the work\r")
    if not r.until(b"agent", 5):
        return False
    time.sleep(0.5)  # the agent is up and its model streams
    r.drain()
    return True


paced = {"pace": 0.02, "content": LONG}
CASES = [
    ("idle", [{"content": "x"}], idle),
    ("paste", [{"content": "x"}], paste),
    ("stream", [paced], stream),
    ("think", [{"pace": 0.02, "reasoning": LONG.replace("lorem", "think")}], think),
    ("tool", [{"tool_calls": [{"name": "bash", "arguments": {"command": "sleep 90"}}]}, {"content": "x"}], tool),
    ("bg", [paced], bg),
]
# At the same time: a case mostly waits between two keys, and all of them have the same load beside them
with multiprocessing.get_context("fork").Pool(len(CASES)) as pool:
    res = dict(pool.starmap(case, CASES, chunksize=1))
if CHECK:
    fails = 0
    base = res["idle"]
    for k, v in res.items():
        ok = v is not None and (k == "idle" or pct(v, 99) <= 3 * pct(base, 99) + 30)
        print(("ok   " if ok else "FAIL ") + f"echo latency {k}" + ("" if v is None else f": p99 {pct(v, 99):.1f} ms (idle {pct(base, 99):.1f} ms)"))
        fails += not ok
    sys.exit(1 if fails else 0)
