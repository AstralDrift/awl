#!/usr/bin/env python3
"""awl beside the Pi coding agent on one machine: size, start, time between calls, memory, CPU, first request.

  python3 arena/beside.py fetch DIR                  download the released programs into DIR (npm and Node needed)
  python3 arena/beside.py run DIR --out FILE.json    measure (about 35 minutes; --quick: a short check of the script)
  python3 arena/beside.py table FILE.json            print the table in docs/comparison.md from a results file

No model runs. A scripted server (this file, `serve`) gives every program the same replies at the same pace, and
the tool calls in them have the same effect: only the argument names differ (`dialect`). Run it as an ordinary
user, with nothing else running. `--awl FILE` measures one more awl beside the release, such as a build of main (`zig
build release`), in a column named after the file. `--drop CMD` names a command that empties the file cache (it needs root); without
it the files of each program are dropped with posix_fadvise, which leaves folders and shared libraries cached.
Each Pi has a compile cache folder of its own in its home: Node skips one that belongs to another user without a word.
Needs Linux, bubblewrap, git, fd and ripgrep (Pi downloads the last two when they are missing).
"""
import argparse
import ctypes
import fcntl
import gc
import hashlib
import json
import os
import platform
import pty
import random
import re
import resource
import select
import selectors
import shutil
import signal
import socket
import statistics
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import urllib.request

AWL = "0.11.1"
PIS = ("1.12.0",)
TOKENIZER = "gpt-tokenizer@4.1.2"  # o200k_base, from npm: the encoding's own host is not needed
CTX = 400000  # the window both are told, so that neither shortens the conversation
THINK, PACE = 0.025, 0.001  # seconds before a reply's first event, and between events (about 1,000 tokens a second)
ASK = "Qxqx"  # the user's words in the first request that is measured; in no system prompt
LETTER = "Ж"  # on no start screen, so its bytes in the output mean that the typed letter shows
WORK, QUICK = 100, 20  # calls in the long run; calls of each kind in a latency session, early and late
now = time.monotonic_ns  # one clock for every process


# ---- the scripted server ----

def events(turn, n, dialect):
    """One reply as a list of server-sent events, a token or so in each, like a live model."""
    def ev(delta, finish=None):
        c = {"id": "r%d" % n, "object": "chat.completion.chunk", "created": 1, "model": "bench",
             "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
        return b"data: " + json.dumps(c).encode() + b"\n\n"

    out = [ev({"role": "assistant", "content": ""})]
    for key, name in (("think", "reasoning_content"), ("text", "content")):
        t = turn.get(key, "")
        out += [ev({name: t[i:i + 4]}) for i in range(0, len(t), 4)]
    if "tool" in turn:
        name, a = turn["tool"], dict(turn["args"])
        if name == "edit":
            a = ({"path": a["path"], "old_string": a["old"], "new_string": a["new"]} if dialect == "awl" else
                 {"path": a["path"], "edits": [{"oldText": a["old"], "newText": a["new"]}]})
        a = json.dumps(a)
        out.append(ev({"tool_calls": [{"index": 0, "id": "call_%d" % n, "type": "function",
                                       "function": {"name": name, "arguments": ""}}]}))
        out += [ev({"tool_calls": [{"index": 0, "function": {"arguments": a[i:i + 4]}}]}) for i in range(0, len(a), 4)]
    out.append(ev({}, "tool_calls" if "tool" in turn else "stop"))
    return out


def serve(port_file):
    """One thread, one select loop: a request is stamped when its last byte is here, whichever connection brings it."""
    gc.disable()
    ls = socket.create_server(("127.0.0.1", 0), backlog=64)
    sel = selectors.DefaultSelector()
    sel.register(ls, selectors.EVENT_READ, None)
    with open(port_file + ".new", "w") as f:
        f.write(str(ls.getsockname()[1]))
    os.rename(port_file + ".new", port_file)
    st = {"plan": [], "log": [], "bodies": [], "conns": 0}

    def answer(c, kind, body, code=200):
        c.sendall(b"HTTP/1.1 %d OK\r\nContent-Type: %s\r\nContent-Length: %d\r\n\r\n" % (code, kind, len(body)) + body)

    def chat(c, first, body):
        full = now()
        k = len(st["log"])
        evs = st["plan"][k] if k < len(st["plan"]) else st["plan"][-1]
        tokens = len(body) // 4
        usage = {"id": "u", "object": "chat.completion.chunk", "created": 1, "model": "bench", "choices": [],
                 "usage": {"prompt_tokens": tokens, "completion_tokens": len(evs), "total_tokens": tokens + len(evs)}}
        parts = [b"%x\r\n%s\r\n" % (len(e), e) for e in evs]
        tail = b"data: " + json.dumps(usage).encode() + b"\n\ndata: [DONE]\n\n"
        last = parts.pop() + b"%x\r\n%s\r\n0\r\n\r\n" % (len(tail), tail)
        row = [first, full, 0, len(body)]
        st["log"].append(row)
        st["bodies"] = [st["bodies"][0] if st["bodies"] else body, body]
        time.sleep(st["think"])
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
        for p in parts:
            c.sendall(p)
            time.sleep(st["pace"])
        row[2] = now()  # taken before the call: the last byte cannot be with the client any earlier
        c.sendall(last)

    while True:
        for key, _ in sel.select():
            if key.data is None:
                c, _ = ls.accept()
                c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                sel.register(c, selectors.EVENT_READ, {"buf": b"", "first": 0})
                st["conns"] += 1
                continue
            c, d = key.fileobj, key.data
            try:
                got = c.recv(1 << 20)
            except OSError:
                got = b""
            if not got:
                sel.unregister(c)
                c.close()
                continue
            d["first"] = d["first"] or now()
            d["buf"] += got
            head, sep, rest = d["buf"].partition(b"\r\n\r\n")
            m = re.search(rb"(?i)\ncontent-length: *(\d+)", head)
            if not sep or len(rest) < (int(m.group(1)) if m else 0):
                if sep and re.search(rb"(?i)\nexpect: *100", head):
                    c.sendall(b"HTTP/1.1 100 Continue\r\n\r\n")
                continue
            path, first = head.split(b" ", 2)[1], d["first"]
            d["buf"], d["first"] = b"", 0
            try:
                if path.endswith(b"/chat/completions"):
                    chat(c, first, rest)
                elif path == b"/plan":
                    p = json.loads(rest)
                    st.update(plan=[events(t, i, p["dialect"]) for i, t in enumerate(p["turns"])],
                              think=p["think"], pace=p["pace"], log=[], bodies=[], conns=0)
                    answer(c, b"application/json", b"{}")
                elif path == b"/log":
                    r = {"log": st["log"], "conns": st["conns"], "bodies": [b.decode() for b in st["bodies"]]}
                    answer(c, b"application/json", json.dumps(r).encode())
                elif path.endswith(b"/models"):
                    r = {"object": "list", "data": [{"id": "bench", "object": "model", "context_length": CTX}]}
                    answer(c, b"application/json", json.dumps(r).encode())
                else:
                    answer(c, b"text/plain", b"no such page", 404)
            except OSError:
                pass  # the client closed the connection


class Server:
    def __init__(self, tmp):
        f = os.path.join(tmp, "port")
        self.p = subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "serve", f])
        while not os.path.exists(f):
            time.sleep(0.01)
        self.url = "http://127.0.0.1:" + open(f).read()

    def call(self, path, body=None):
        data = None if body is None else json.dumps(body).encode()
        with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(self.url + path, data, timeout=30) as r:
            return json.loads(r.read())

    def plan(self, dialect, turns, think=THINK, pace=PACE):
        self.call("/plan", {"dialect": dialect, "turns": turns, "think": think, "pace": pace})


# ---- the work the replies ask for ----

def project(d):
    """A small code project, the same bytes every time."""
    rnd = random.Random(7)
    words = "count index total cache value limit order query state batch range token frame block entry field".split()
    os.makedirs(os.path.join(d, "src"))
    for f in range(60):
        out = ['"""Module %d: %s helpers."""\n\nimport math\n\n' % (f, rnd.choice(words))]
        for k in range(rnd.randint(8, 24)):
            a, b, c = rnd.sample(words, 3)
            out.append("def %s_%d_%d(%s, %s):\n    # keep the %s in step with the %s\n    %s = %s * %d + len(str(%s))\n"
                       "    if %s > %d:\n        %s = math.floor(%s / %d)\n    return %s + %d%02d\n\n\n" % (
                           a, f, k, b, c, b, c, a, b, rnd.randint(2, 99), c, a, rnd.randint(100, 999), a, a,
                           rnd.randint(2, 9), a, f + 1, k))
        with open(os.path.join(d, "src", "m%02d.py" % f), "w") as h:
            h.write("".join(out))
    with open(os.path.join(d, "small.txt"), "w") as h:
        h.write("one short line\n" * 12)
    env = {"PATH": os.environ["PATH"], "HOME": d, "GIT_CONFIG_NOSYSTEM": "1"}
    for c in (["init", "-q", "-b", "main"], ["add", "-A"], ["-c", "user.name=b", "-c", "user.email=b@b", "commit", "-qm", "start"]):
        subprocess.run(["git", *c], cwd=d, env=env, check=True)


def work(d, n):
    """n turns: 40% reads, 40% commands, 15% edits, 5% new files. Every edit is of a file read just before."""
    rnd, turns, seen, used = random.Random(11), [], [], set()
    think = ("The caller passes the value on, so the limit has to hold before the batch is split. "
             "I should look at where the index is set and check that the total stays the same. ")
    for i in range(n):
        k = i % 20
        t = {"think": (think * 4)[:rnd.randint(150, 650)]}
        if k % 4 == 0:
            t["text"] = "Next I look at how this part is used."
        if k in (0, 2, 4, 6, 9, 11, 14, 17):
            f = "src/m%02d.py" % (len(seen) % 60)
            seen.append(f)
            t.update(tool="read", args={"path": f})
        elif k in (3, 10, 18):
            f = seen[-1]
            old = next(m for m in re.findall(r"return \w+ \+ \d+\n", open(os.path.join(d, f)).read()) if (f, m) not in used)
            used.add((f, old))
            t.update(tool="edit", args={"path": f, "old": old, "new": old[:-1] + " - 1\n"})
        elif k == 13:
            t.update(tool="write", args={"path": "src/new%d.py" % i, "content": "".join(
                "def added_%d_%d(value):\n    return value + %d\n\n\n" % (i, j, j) for j in range(25))})
        else:
            c = {1: "grep -n 'math.floor' src/m0%d.py" % (i % 9), 5: "ls -la src", 7: "sed -n '1,60p' src/m%02d.py" % (30 + i % 30),
                 8: "wc -l src/*.py | tail -3", 12: "grep -rn 'cache_' src | head -40", 15: "git status --short",
                 16: "python3 -m py_compile %s && echo ok" % seen[-1], 19: "sleep 0.1; git diff --stat"}[k]
            t.update(tool="bash", args={"command": c})
        turns.append(t)
    return turns


def quick(n):
    one = [{"tool": "bash", "args": {"command": "true"}}, {"tool": "read", "args": {"path": "small.txt"}}]
    return [dict(t, think="One small step.") for _ in range(n) for t in one]


DONE = {"text": "All done."}


# ---- the programs ----

class Arm:
    def __init__(self, name, base, cmd, dialect, env, parts):
        self.name, self.cmd, self.dialect, self.parts = name, cmd, dialect, parts
        self.home = os.path.join(base, "home-" + name.replace(" ", "-"))
        self.extra = env
        self.cache = os.path.join(self.home, "compile-cache") if dialect == "pi" else None
        self.node = "npm" in name  # runs on Node, whose compile cache Pi's launcher turns on; the release build is made with Bun

    def fresh(self, url):
        """An empty home, but for the one setting each program cannot do without: where the server is."""
        shutil.rmtree(self.home, ignore_errors=True)
        os.makedirs(self.home)
        self.env = {"HOME": self.home, "PATH": os.environ["PATH"], "TERM": "xterm-256color", "LANG": "C.UTF-8",
                    "USER": "bench", "SHELL": "/bin/bash", **self.extra}
        if self.dialect == "awl":
            self.env["AWL_URL"] = url
        else:
            os.makedirs(self.cache)
            self.env["NODE_COMPILE_CACHE"] = self.cache
            a = os.path.join(self.home, ".pi", "agent")
            os.makedirs(a)
            model = {"id": "bench", "reasoning": True, "contextWindow": CTX, "maxTokens": 65536}
            with open(os.path.join(a, "models.json"), "w") as f:
                json.dump({"providers": {"bench": {"baseUrl": url + "/v1", "api": "openai-completions", "apiKey": "none",
                                                   "models": [model]}}}, f)
            with open(os.path.join(a, "settings.json"), "w") as f:
                json.dump({"defaultProvider": "bench", "defaultModel": "bench"}, f)


    def cached(self):
        """What the compile cache holds. Without it Pi on Node starts slower, and nothing says so: that ends the script."""
        s = size(self.cache)
        if self.node and (not s["bytes"] or any(os.stat(f).st_uid != os.getuid() for f in files(self.cache))):
            sys.exit("%s: Node's compile cache in %s is empty or another user's" % (self.name, self.cache))
        return s


def arms(base, more=None):
    awl = os.path.join(base, "awl-linux-x86_64")
    node = os.path.realpath(shutil.which("node"))
    out = [Arm("awl", base, [awl], "awl", {}, [awl, shutil.which("bwrap")]),
           Arm("awl, sandbox off", base, [awl], "awl", {"AWL_SANDBOX": "off"}, [awl])]
    if more:
        more = os.path.realpath(more)
        out.append(Arm(os.path.basename(more), base, [more], "awl", {}, [more, shutil.which("bwrap")]))
    for v in PIS:
        npm = os.path.join(base, "npm-" + v)
        out.append(Arm("Pi %s npm" % v, base, [os.path.join(npm, "bin", "pi")], "pi", {"PI_OFFLINE": "1"}, [npm, node]))
        rel = os.path.join(base, "release-" + v, "pi")
        out.append(Arm("Pi %s release" % v, base, [os.path.join(rel, "pi")], "pi", {"PI_OFFLINE": "1"}, [rel]))
    return out


def files(path):
    if os.path.isfile(path):
        return [path]
    return [os.path.join(d, f) for d, _, fs in os.walk(path) for f in fs if not os.path.islink(os.path.join(d, f))]


def size(path):
    fs = files(path)
    return {"bytes": sum(os.path.getsize(f) for f in fs), "files": len(fs)}


def drop(arm, cmd):
    """Put the program's files out of memory."""
    os.sync()
    if cmd:
        subprocess.run(cmd, shell=True, check=True)
        return
    for f in [f for p in [*arm.parts, arm.cache] if p for f in files(p)]:
        fd = os.open(f, os.O_RDONLY)
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        os.close(fd)


# ---- one run ----

def tree(root):
    """The process ids of root and all its descendants."""
    kids = {}
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                with open("/proc/%s/stat" % p) as f:
                    kids.setdefault(int(f.read().rpartition(")")[2].split()[1]), []).append(int(p))
            except OSError:
                pass  # it ended
    out, todo = [], [root]
    while todo:
        p = todo.pop()
        out.append(p)
        todo += kids.get(p, [])
    return out


def memory(root):
    """PSS and RSS in kB of the tree, how many processes, and how many of them could not be read."""
    pss = rss = n = bad = 0
    for p in tree(root):
        try:
            with open("/proc/%d/smaps_rollup" % p) as f:
                t = f.read()
            pss += int(re.search(r"\nPss: +(\d+)", t).group(1))
            rss += int(re.search(r"\nRss: +(\d+)", t).group(1))
            n += 1
        except PermissionError:
            bad += 1
        except (OSError, AttributeError):
            pass  # it ended
    return pss, rss, n, bad


def reap(p):
    """Wait for the program and for whatever it left behind (this process is their subreaper): CPU ms, and how many it left."""
    _, status, ru = os.wait4(p.pid, 0)
    p.returncode = os.waitstatus_to_exitcode(status)
    cpu, end, left = ru.ru_utime + ru.ru_stime, time.monotonic() + 5, 0
    while time.monotonic() < end:
        try:
            pid, _, r2 = os.wait4(-1, os.WNOHANG)
        except ChildProcessError:
            break
        if pid == 0:
            if len(tree(os.getpid())) <= 2:  # this process and the server
                break
            time.sleep(0.01)
        elif pid:
            cpu, left = cpu + r2.ru_utime + r2.ru_stime, left + 1
    return cpu * 1000, left


def shot(arm, srv, turns, cwd, sample=False, prompt="Please do the next step.", **pace):
    """One one-shot run: what the server saw, CPU, exit, and with `sample` the peak memory of the tree."""
    srv.plan(arm.dialect, turns, **pace)
    with tempfile.TemporaryFile() as err:
        t0 = now()
        p = subprocess.Popen([*arm.cmd, "-p", prompt], cwd=cwd, env=arm.env, stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=err, start_new_session=True)
        peak, stop = [0, 0, 0, 0, 0], threading.Event()

        def look():
            while not stop.wait(0.005):
                m = memory(p.pid)
                peak[:] = [max(peak[0], m[0]), max(peak[1], m[1]), max(peak[2], m[2]), max(peak[3], m[3]), peak[4] + 1]
        th = threading.Thread(target=look)
        if sample:
            th.start()
        os.waitid(os.P_PID, p.pid, os.WEXITED | os.WNOWAIT)
        t1 = now()
        stop.set()
        if sample:
            th.join()
        cpu, left = reap(p)
        err.seek(0)
        text = err.read().decode(errors="replace")
    log = srv.call("/log")
    if p.returncode != 0 or len(log["log"]) != len(turns):
        sys.exit("%s: exit %d, %d requests of %d\n%s" % (arm.name, p.returncode, len(log["log"]), len(turns), text[-2000:]))
    return {"t0": t0, "wall": (t1 - t0) / 1e6, "cpu": cpu, "left": left, "peak": peak, **log}


REPLIES = [  # what a terminal such as xterm answers; a program that waits for an answer gets it at once
    (rb"\x1b\[0?c", b"\x1b[?62;22c"), (rb"\x1b\[>0?c", b"\x1b[>41;390;0c"), (rb"\x1b\[>0?q", b"\x1bP>|XTerm(390)\x1b\\"),
    (rb"\x1b\[\?u", b"\x1b[?0u"), (rb"\x1b\[5n", b"\x1b[0n"), (rb"\x1b\[6n", b"\x1b[1;1R"), (rb"\x1b\[16t", b"\x1b[6;18;9t"),
    (rb"\x1b\[14t", b"\x1b[4;720;1080t"), (rb"\x1b\[18t", b"\x1b[8;40;120t"), (rb"\x1b\[\?996n", b"\x1b[?997;1n"),
    (rb"\x1b\]10;\?(?:\x07|\x1b\\)", b"\x1b]10;rgb:dddd/dddd/dddd\x1b\\"),
    (rb"\x1b\]11;\?(?:\x07|\x1b\\)", b"\x1b]11;rgb:1111/1111/1111\x1b\\"),
    (rb"\x1b\]4;(\d+);\?(?:\x07|\x1b\\)", b"\x1b]4;\\1;rgb:8888/8888/8888\x1b\\"),
    (rb"\x1b\[\?(\d+)\$p", b"\x1b[?\\1;2$y")]
ASKS = re.compile(b"|".join(b"(?:%s)" % re.sub(rb"\((?!\?)", b"(?:", r) for r, _ in REPLIES))


def screen(arm, srv, cwd, idle=0.0, save=None):
    """Start the terminal UI, type a letter every 5 ms until one shows. ms to that, and with `idle` the memory after it."""
    srv.plan(arm.dialect, [DONE])
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 1080, 720))
    a = termios.tcgetattr(slave)
    a[3] &= ~termios.ECHO  # else the kernel itself would show the letter before the program has started
    termios.tcsetattr(slave, termios.TCSANOW, a)
    t0 = now()
    p = subprocess.Popen(arm.cmd, cwd=cwd, env=arm.env, stdin=slave, stdout=slave, stderr=slave, start_new_session=True,
                         preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
    os.close(slave)
    seen, done, ready, painted, typed, want = b"", 0, 0, 0, 0, LETTER.encode()
    end = time.monotonic() + 60
    while time.monotonic() < end:
        r, _, _ = select.select([master], [], [], 0.005)
        if r:
            got = os.read(master, 1 << 16)
            t = now()
            seen += got
            painted = painted or t
            for m in ASKS.finditer(seen, done):
                for ask, reply in REPLIES:
                    q = re.fullmatch(ask, m.group())
                    if q:
                        os.write(master, q.expand(reply.replace(b"\x1b\\", b"\x1b\\\\")))
                done = m.end()
            if not ready and want in seen:
                ready, end = t, time.monotonic() + idle
        if not ready and now() - typed >= 5_000_000:
            typed = now()
            os.write(master, want)
    mem = memory(p.pid) if idle else None
    if save:
        with open(save, "wb") as f:
            f.write(seen)
    try:  # Ctrl-C clears the line, then Ctrl-D quits; a clean end lets Node keep its compile cache for the next start
        for k in (b"\x03", b"\x04"):
            os.write(master, k)
            quit_by = time.monotonic() + 0.3
            while time.monotonic() < quit_by and select.select([master], [], [], 0.1)[0]:
                os.read(master, 1 << 16)
        quit_by = time.monotonic() + 3
        while time.monotonic() < quit_by and not os.waitid(os.P_PID, p.pid, os.WEXITED | os.WNOWAIT | os.WNOHANG):
            if select.select([master], [], [], 0.05)[0]:
                os.read(master, 1 << 16)
    except OSError:
        pass  # it has closed the terminal
    clean = bool(os.waitid(os.P_PID, p.pid, os.WEXITED | os.WNOWAIT | os.WNOHANG))
    for q in [] if clean else reversed(tree(p.pid)):  # only what this run started
        try:
            os.kill(q, signal.SIGKILL)
        except ProcessLookupError:
            pass
    reap(p)
    os.close(master)
    if not ready:
        sys.exit("%s: the typed letter never showed\n%r" % (arm.name, seen[-2000:]))
    return {"ready": (ready - t0) / 1e6, "painted": (painted - t0) / 1e6, "mem": mem, "clean": clean}


# ---- all of it ----

def order(xs, r):
    """Another order each round: rotated by one, and every second round backwards."""
    xs = xs[r % len(xs):] + xs[:r % len(xs)]
    return xs[::-1] if r % 2 else xs


def digest(d):
    h = hashlib.sha256()
    for f in sorted(files(os.path.join(d, "src"))):
        if "__pycache__" not in f:
            h.update(os.path.relpath(f, d).encode() + open(f, "rb").read())
    return h.hexdigest()[:16]


def tokens(base, text):
    js = ("const {countTokens}=require(process.argv[1]+'/node_modules/gpt-tokenizer/cjs/encoding/o200k_base');"
          "console.log(countTokens(require('fs').readFileSync(0,'utf8')))")
    r = subprocess.run(["node", "-e", js, os.path.join(base, "tokenizer")], input=text.encode(), stdout=subprocess.PIPE, check=True)
    return int(r.stdout)


def first_request(base, body, prompt):
    b = json.loads(body)
    texts = []
    for m in b["messages"]:
        c = m["content"]
        texts.append(c if isinstance(c, str) else "".join(x.get("text", "") for x in c))
    said = "\n".join(texts).replace(prompt, "", 1)
    tools = json.dumps(b.get("tools", []), separators=(",", ":"), ensure_ascii=False)
    return {"bytes": len(body.encode()) - len(prompt), "text_bytes": len(said.encode()), "tools_bytes": len(tools.encode()),
            "tokens": tokens(base, said) + tokens(base, tools), "tools": [t["function"]["name"] for t in b.get("tools", [])],
            "other": {k: v for k, v in b.items() if k not in ("messages", "tools")}}


def run(o):
    if os.getuid() == 0:
        sys.exit("run this as an ordinary user, not root")
    resource.setrlimit(resource.RLIMIT_NPROC, (1024, 1024))  # a hard stop for a run that goes wrong; far above any peak here
    resource.setrlimit(resource.RLIMIT_DATA, (6 << 30, 6 << 30))
    ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER: orphans' CPU time counts too
    base = os.path.realpath(o.dir)
    todo = arms(base, o.awl)
    keep = {a.name: os.path.join(o.keep, a.name.replace(" ", "-") + ".json") for a in todo} if o.keep else {}
    try:  # a result that cannot be written is found out now, not after the runs
        for f in (o.out, *keep.values()):
            os.makedirs(os.path.dirname(f) or ".", exist_ok=True)
            open(f, "a").close()
    except OSError as e:
        sys.exit("cannot write %s: %s" % (e.filename, e.strerror))
    starts, longs, sessions = (3, 1, 1) if o.quick else (20, 5, 10)
    tmp = tempfile.mkdtemp(prefix="run-", dir=base)
    srv = Server(tmp)
    raw = {a.name: {k: [] for k in ("oneshot_warm", "oneshot_cold", "ready_warm", "ready_cold", "idle", "cpu", "wall",
                                    "peak", "gaps", "conns", "load")} for a in todo}
    empty, golden = os.path.join(tmp, "empty"), os.path.join(tmp, "golden")
    os.makedirs(empty)
    os.makedirs(golden)
    project(golden)
    turns = work(golden, WORK)
    session = quick(QUICK) + work(golden, 60) + quick(QUICK) + [DONE]
    say = (lambda *a: print("%6.0f s" % time.monotonic(), *a, file=sys.stderr, flush=True))

    def copy():
        d = os.path.join(tmp, "work")
        shutil.rmtree(d, ignore_errors=True)
        shutil.copytree(golden, d)
        return d

    out = {"sizes": {a.name: {os.path.relpath(p, base) if p.startswith(base) else p: size(p) for p in a.parts} for a in todo}}
    for a in todo:
        a.fresh(srv.url)
        r = shot(a, srv, [DONE], empty, prompt=ASK)
        raw[a.name]["first"] = first_request(base, r["bodies"][0], ASK)
        screen(a, srv, empty, idle=2.0, save=os.path.join(tmp, "screen-" + a.name.replace(" ", "-")))  # first-use work done once
    out["compile_cache"] = {a.name: a.cached() for a in todo if a.cache}
    say("start")
    for i in range(starts):
        for a in order(todo, i):
            for cold in (True, False):
                w = "cold" if cold else "warm"
                raw[a.name]["load"].append(os.getloadavg()[0])
                if cold:
                    drop(a, o.drop)
                else:
                    shot(a, srv, [DONE], empty)
                r = shot(a, srv, [DONE], empty)
                raw[a.name]["oneshot_" + w].append((r["log"][0][1] - r["t0"]) / 1e6)
                if cold:
                    drop(a, o.drop)
                s = screen(a, srv, empty)
                raw[a.name]["ready_" + w].append(s["ready"])
                raw[a.name]["killed"] = raw[a.name].get("killed", 0) + (not s["clean"])
    say("idle memory")
    for i in range(longs):
        for a in order(todo, i):
            raw[a.name]["idle"].append(screen(a, srv, empty, idle=5.0)["mem"])
    say("long run")
    hashes = set()
    for i in range(longs):
        for sample in (False, True):  # CPU time and memory in runs of their own: looking costs CPU time
            for a in order(todo, i):
                d = copy()
                r = shot(a, srv, [*turns, DONE], d, sample=sample)
                hashes.add(digest(d))
                w = raw[a.name]
                if sample:
                    w["peak"].append(r["peak"])
                else:
                    w["cpu"].append(r["cpu"])
                    w["wall"].append(r["wall"])
                    w["conns"].append(r["conns"])
                    w["last_body"] = r["log"][-1][3]
                    w["body_shrank"] = any(y[3] < x[3] for x, y in zip(r["log"], r["log"][1:]))
                    w["left"] = r["left"]
                    if keep:
                        with open(keep[a.name], "w") as f:
                            f.write(r["bodies"][1])
    alone = []
    for i in range(longs):
        d = copy()
        t0 = resource.getrusage(resource.RUSAGE_CHILDREN)
        for t in turns:
            if t["tool"] == "bash":
                subprocess.run(["bash", "-c", t["args"]["command"]], cwd=d, env=todo[0].env, stdout=subprocess.DEVNULL)
        t1 = resource.getrusage(resource.RUSAGE_CHILDREN)
        alone.append((t1.ru_utime + t1.ru_stime - t0.ru_utime - t0.ru_stime) * 1000)
    out["commands_alone_cpu_ms"] = alone
    out["same_files_after"] = len(hashes) == 1 and digest(golden) not in hashes
    say("between calls")
    for i in range(sessions):
        for a in order(todo, i):
            r = shot(a, srv, session, copy())["log"]
            gap = [[(y[1] - x[2]) / 1e6, (y[0] - x[2]) / 1e6] for x, y in zip(r, r[1:])]  # to the last byte, to the first
            raw[a.name]["gaps"].append({"true_early": gap[0:40:2], "read_early": gap[1:40:2],
                                        "true_late": gap[100:140:2], "read_late": gap[101:140:2]})
    out["compile_cache_after"] = {a.name: a.cached() for a in todo if a.cache}
    say("done")
    srv.p.kill()
    srv.p.wait()
    cpu = re.search(r"model name\s*: (.*)", open("/proc/cpuinfo").read()).group(1)
    osname = re.search(r'PRETTY_NAME="(.*)"', open("/etc/os-release").read()).group(1)
    v = (lambda *c: subprocess.run(c, stdout=subprocess.PIPE, text=True).stdout.strip().splitlines()[0])
    out["machine"] = {"cpu": cpu, "cores": os.cpu_count(), "memory_kb": int(open("/proc/meminfo").readline().split()[1]),
                      "kernel": platform.release(), "os": osname, "date": time.strftime("%Y-%m-%d", time.gmtime()),
                      "node": v("node", "--version"), "bwrap": v("bwrap", "--version"), "python": platform.python_version()}
    out["method"] = {"cold": o.drop or "posix_fadvise on the program's files", "think_ms": THINK * 1000, "pace_ms": PACE * 1000, "context": CTX,
                     "tokenizer": TOKENIZER + " o200k_base", "starts": starts, "long_runs": longs, "sessions": sessions,
                     "events_long_run": sum(len(events(t, 0, "awl")) for t in turns),
                     "env": {a.name: {k: x for k, x in a.env.items() if k not in ("HOME", "PATH", "NODE_COMPILE_CACHE")} for a in todo}}
    out["raw"] = raw
    shutil.rmtree(tmp, ignore_errors=True)
    text = json.dumps(json.loads(json.dumps(out), parse_float=lambda x: round(float(x), 2)), separators=(",", ":"), ensure_ascii=False)
    with open(o.out, "w") as f:
        f.write(text.replace('},"', '},\n"') + "\n")


# ---- the programs' files, and the table ----

def fetch(o):
    base = os.path.realpath(o.dir)
    os.makedirs(base, exist_ok=True)

    def get(url, name, sums):
        for u, f in ((url + name, name), (url + "SHA256SUMS", "SHA256SUMS")):
            with urllib.request.urlopen(u) as r, open(os.path.join(sums, f), "wb") as h:
                shutil.copyfileobj(r, h)
        want = dict(reversed(x.split()) for x in open(os.path.join(sums, "SHA256SUMS")))[name]
        have = hashlib.sha256(open(os.path.join(sums, name), "rb").read()).hexdigest()
        if want != have:
            sys.exit("%s: checksum %s, expected %s" % (name, have, want))
        print("checksum ok", name, have)

    get("https://github.com/AstralDrift/awl/releases/download/v%s/" % AWL, "awl-linux-x86_64", base)
    os.chmod(os.path.join(base, "awl-linux-x86_64"), 0o755)
    npm = ["npm", "install", "--ignore-scripts", "--no-audit", "--no-fund", "--prefix"]
    subprocess.run([*npm, os.path.join(base, "tokenizer"), TOKENIZER], check=True)
    for v in PIS:
        subprocess.run([*npm, os.path.join(base, "npm-" + v), "-g", "@earendil-works/pi-coding-agent@" + v], check=True)
        d = os.path.join(base, "release-" + v)
        os.makedirs(d, exist_ok=True)
        get("https://github.com/earendil-works/pi/releases/download/v%s/" % v, "pi-linux-x64.tar.gz", d)
        subprocess.run(["tar", "-xzf", "pi-linux-x64.tar.gz", "--no-same-owner"], cwd=d, check=True)


def table(o):
    j = json.load(open(o.file))
    raw, names = j["raw"], list(j["raw"])

    def p95(xs):
        return sorted(xs)[max(0, -(-95 * len(xs) // 100) - 1)]

    def num(x):
        return "{:,.0f}".format(x) if x >= 100 else "%.1f" % x if x >= 10 else "%.2f" % x

    def mid(xs):
        return "%s (%s to %s)" % (num(statistics.median(xs)), num(min(xs)), num(max(xs)))

    def tail(xs):
        return "%s / %s" % (num(statistics.median(xs)), num(p95(xs)))

    rows = [("Program, bytes", [("{:,}".format(next(iter(j["sizes"][n].values()))["bytes"])) for n in names]),
            ("Files in it", [str(next(iter(j["sizes"][n].values()))["files"]) for n in names]),
            ("Also needed, bytes", ["; ".join("{} {:,}".format(os.path.basename(p), s["bytes"]) for p, s in
                                              list(j["sizes"][n].items())[1:]) or "nothing" for n in names])]
    for key, label in (("oneshot_warm", "Start to first request, warm, ms"), ("oneshot_cold", "Start to first request, cold, ms"),
                       ("ready_warm", "Start to a typed letter, warm, ms"), ("ready_cold", "Start to a typed letter, cold, ms")):
        rows.append((label, [mid(raw[n][key]) for n in names]))
    for key, label in (("true_early", "`true`, calls 1 to 40"), ("true_late", "`true`, calls 101 to 140"),
                       ("read_early", "small read, calls 1 to 40"), ("read_late", "small read, calls 101 to 140")):
        rows.append(("Between calls, %s, median / p95 ms" % label,
                     [tail([g[0] for s in raw[n]["gaps"] for g in s[key]]) for n in names]))
    for i, w in ((0, "PSS"), (1, "RSS")):
        rows.append(("Idle at the prompt, %s, MB" % w, [mid([m[i] / 1024 for m in raw[n]["idle"]]) for n in names]))
        rows.append(("Peak in the 100-call run, %s, MB" % w, [mid([m[i] / 1024 for m in raw[n]["peak"]]) for n in names]))
    rows.append(("CPU time of the 100-call run, s", [mid([c / 1000 for c in raw[n]["cpu"]]) for n in names]))
    rows.append(("Wall time of the 100-call run, s", [mid([c / 1000 for c in raw[n]["wall"]]) for n in names]))
    rows.append(("First request without the user's words, bytes", ["{:,}".format(raw[n]["first"]["bytes"]) for n in names]))
    rows.append(("The same, tokens", ["{:,}".format(raw[n]["first"]["tokens"]) for n in names]))
    rows.append(("Last request of the 100-call run, bytes", ["{:,}".format(raw[n]["last_body"]) for n in names]))
    print("| | " + " | ".join(names) + " |\n|---|" + "---:|" * len(names))
    for label, cells in rows:
        print("| %s | %s |" % (label, " | ".join(cells)))


def main():
    if sys.argv[1:2] == ["serve"]:
        return serve(sys.argv[2])
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    s = p.add_subparsers(required=True)
    f = s.add_parser("fetch")
    f.add_argument("dir")
    f.set_defaults(go=fetch)
    r = s.add_parser("run")
    r.add_argument("dir")
    r.add_argument("--out", required=True)
    r.add_argument("--drop")
    r.add_argument("--awl", help="one more awl program to measure")
    r.add_argument("--keep", help="a folder for the last request of each program's long run")
    r.add_argument("--quick", action="store_true")
    r.set_defaults(go=run)
    t = s.add_parser("table")
    t.add_argument("file")
    t.set_defaults(go=table)
    o = p.parse_args()
    o.go(o)


if __name__ == "__main__":
    main()
