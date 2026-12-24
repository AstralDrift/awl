"""What the welcome costs, in a pseudo-terminal that answers as Ghostty does and draws nothing.
Usage: python3 tests/welcome_latency.py [-n RUNS] [--full] LABEL=AWL:MODE ...
MODE is an AWL_WELCOME value, or `default` for none. The cases take turns, two warm-ups each are dropped.
Per run: ms from launch to the prompt; ms from launch to the echo of a key typed at once; ms from key to echo for
15 keys 60 ms apart, through the animation; CPU ms until 1.3 s, and in the second after; pictures and KB sent; KB resident
at the end and at most. Median / p95."""
import fcntl
import os
import pty
import re
import select
import signal
import statistics
import struct
import sys
import tempfile
import termios
import time

PROMPT = "\u203a ".encode()
COLORS = b"\x1b]10;rgb:a9a9/b1b1/d6d6\x1b\\\x1b]11;rgb:1a1a/1b1b/2626\x1b\\\x1b[?62c"
ASKED = re.compile(rb"\x1b_G([^;\x1b]*)[^\x1b]*\x1b\\|\x1b\[c")
NAMES = ["prompt", "first key", "key", "worst key", "cpu", "cpu after", "pictures", "KB sent", "rss KB", "peak KB"]


class Run:
    def __init__(self, awl, mode, home, full):
        env = {"HOME": home, "PATH": os.environ["PATH"], "TERM": "xterm-ghostty", "COLORTERM": "truecolor", "AWL_MODEL": "fake-model",
               "AWL_URL": "http://127.0.0.1:1", "AWL_ACCOUNTS": "off", "AWL_AGY": "off"}
        if mode != "default":
            env["AWL_WELCOME"] = mode
        self.out, self.seen, self.pictures = bytearray(), 0, 0
        self.t0 = time.perf_counter()
        self.pid, self.fd = pty.fork()
        if not self.pid:
            os.chdir(home)
            fcntl.ioctl(1, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 1000, 800))
            os.execve(awl, [awl] + ["--full"] * full, env)

    def ms(self):
        return (time.perf_counter() - self.t0) * 1000

    def until(self, needle, end, start=0):
        """Read and answer until `needle` came after `start` or run time `end` (ms); the time it came."""
        while True:
            if needle and self.out.find(needle, start) >= 0:
                return self.at
            left = end - self.ms()
            if left <= 0:
                if needle:
                    raise TimeoutError(needle)
                return end
            if not select.select([self.fd], [], [], left / 1000)[0]:
                continue
            self.out += os.read(self.fd, 65536)
            self.at = self.ms()
            for m in ASKED.finditer(self.out, self.seen):
                self.seen = m.end()
                if not m.group(1):
                    os.write(self.fd, COLORS)
                elif b"q=2" not in m.group(1) and b"a=d" not in m.group(1):
                    self.pictures += b"a=T" in m.group(1)
                    os.write(self.fd, b"\x1b_G" + re.search(rb"i=\d+", m.group(1)).group(0) + b";OK\x1b\\")

    def cpu(self):
        with open("/proc/%d/schedstat" % self.pid) as f:
            return int(f.read().split()[0]) / 1e6

    def status(self, name):
        with open("/proc/%d/status" % self.pid) as f:
            return int(re.search(name + r":\s+(\d+)", f.read()).group(1))


def sample(awl, mode, full):
    with tempfile.TemporaryDirectory() as home:
        r = Run(awl, mode, home, full)
        try:
            os.write(r.fd, b"~")
            prompt = r.until(PROMPT, 5000)
            first = r.until(b"~", 5000, r.out.find(PROMPT))
            keys = []
            for i in range(15):
                r.until(None, first + 60 * (i + 1))
                at, t, c = len(r.out), r.ms(), b"%c" % (65 + i)
                os.write(r.fd, c)
                keys.append(r.until(c, t + 5000, at) - t)
            r.until(None, 1300)
            a = r.cpu()
            sent = len(r.out)
            r.until(None, 2300)
            return [prompt, first, statistics.median(keys), max(keys), a, r.cpu() - a, r.pictures, sent / 1024, r.status("VmRSS"), r.status("VmHWM")]
        finally:
            os.kill(r.pid, signal.SIGKILL)
            os.waitpid(r.pid, 0)
            os.close(r.fd)


def main():
    args = sys.argv[1:]
    full = "--full" in args
    if full:
        args.remove("--full")
    n = 30
    if args[:1] == ["-n"]:
        n, args = int(args[1]), args[2:]
    if not args:
        raise SystemExit(__doc__)
    cases = [re.fullmatch(r"(.+?)=(.+):(\w+)", a).groups() for a in args]
    got = [[] for _ in cases]
    for i in range(n + 2):
        for k in range(len(cases)):
            c = (i + k) % len(cases)
            r = sample(os.path.abspath(cases[c][1]), cases[c][2], full)
            if i >= 2:
                got[c].append(r)
    print("%-16s" % ("%d runs" % n), *("%-15s" % x for x in NAMES))
    for c, runs in zip(cases, got, strict=True):
        cols = [(statistics.median(v), sorted(v)[min(n - 1, round(0.95 * n))]) for v in zip(*runs, strict=True)]
        print("%-16s" % c[0], *("%-15s" % ("%.6g / %.6g" % (round(a, 2), round(b, 2))) for a, b in cols))


if __name__ == "__main__":
    main()
