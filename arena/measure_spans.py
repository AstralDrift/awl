#!/usr/bin/env python3
"""What do the times in awl's session file cover? Each recorded span beside a clock outside awl.

  python3 arena/measure_spans.py [AWL] [--rounds N]      AWL: the binary (default zig-out/bin/awl); under a minute

Runs `awl -p` against a scripted server of its own on localhost: no model, no root, nothing of yours is read or written,
all files in one temporary folder that is removed at the end. Only an empty /tmp/tmux-UID stays, which awl's sandbox makes
where there is none: another awl may be using it by then. The numbers are only good on a quiet machine: it prints the load,
and warns.

The clock outside awl:
  - the server stamps each request's first and last byte as it reads them, and each part of a reply just before it sends it.
    So what it sees lies inside what awl did: awl's span can only be larger.
  - each command stamps its own first and last moment (bash's EPOCHREALTIME, no process started for it).

awl writes a time `t` (wall clock) and a length `ms` (monotonic clock), both cut to whole ms. In a request or tool record
`t` is the span's start: it really starts 0 to 1 ms after `t`, lasts 0 to 1 ms longer than `ms`, and ends 0 to 2 ms after
`t + ms`. In an end record `t` is the run's end: the run ends 0 to 1 ms after `t`, and started up to 1 ms before or after
`t - ms`. The waits here are spread evenly over the parts of a ms, so each cut takes 0.5 ms in the mean. The tables add
that where they say "corrected", and "+-" is two standard errors: what is left of the cut, and of the spans' own spread,
after so many. A stretch near 0 can so come out a little below it.

What it could not measure is printed as "unknown".
"""
import os
import signal
import sys

SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def stop(number, frame):
    for s in SIGNALS:
        signal.signal(s, signal.SIG_IGN)
    os.write(2, b"measure_spans: stopped; no result\n")
    sys.exit(130)


for s in SIGNALS:  # before the other imports: they take longer than some let pass before they press ctrl-c
    signal.signal(s, stop)

import argparse
import ctypes
import datetime
import gc
import glob
import json
import math
import platform
import re
import select
import shutil
import socket
import subprocess
import tempfile
import threading
import time

STEPS = 25  # replies with calls in one run, two commands in each
MARK = "measure-main"  # in the prompt of a run; a subagent's requests do not have it
BEFORE, AFTER = "tool span starts -> command's first moment", "command's last moment -> tool span ends"
TOGETHER, ARRIVES = "together", "request's first byte in -> its last byte in"
NOTES = {BEFORE: "(twice)", AFTER: "(twice)", TOGETHER: "by the outside clock alone; the parts add up to it", ARRIVES: "not in the sum"}
BELOW = "A stretch near 0 can come out a little below it: that is what is left of the cut, not a negative time.\n"
STAMPS = re.compile(r"spans (\d+)[.,](\d{6}) (\d+)[.,](\d{6}) (in|out)side")
LEFT_OUT = [  # what a user could ask about and this script does not answer
    ("a real server's queue, prompt reading and network", "awl reads and records none; ttft_ms holds them all, together with its own part"),
    ("approval ms", "nobody is asked under -p; it is part of the ms of the call that was asked for (docs/log.md)"),
    ("spans in the full-screen interface, and shell ms", "only -p is run"),
    ("tool ms with the snapshots of the files around a command", "awl takes them in the full-screen interface or with AWL_CHANGES=on"),
    ("compaction, MCP tools, background jobs, TLS", "not run"),
]


def part(k):
    """A part of 1: over successive k they cover 0 to 1 evenly (golden ratio)."""
    return k * 0.6180339887498949 % 1


def now():
    return time.monotonic_ns() / 1e6


def die(text):
    raise SystemExit("measure_spans: " + text)


def wall_offset():
    """Wall clock less monotonic clock, in ms: the best of 50 tries, read between two monotonic stamps."""
    tries = []
    for _ in range(50):
        a, w, b = time.monotonic_ns(), time.time_ns(), time.monotonic_ns()
        tries.append((b - a, w - (a + b) // 2))
    return min(tries)[1] / 1e6


# ---- the server ----

class Server:
    """Answers from a script and stamps. One thread a connection; between replies all of them wait."""

    def __init__(self):
        self.sock = socket.create_server(("127.0.0.1", 0), backlog=64)
        self.url = "http://127.0.0.1:%d" % self.sock.getsockname()[1]
        self.wrong = None
        self.plan([])
        threading.Thread(target=self.accept, daemon=True).start()

    def plan(self, steps, sub=None, seed=0):
        self.steps, self.sub, self.seed = steps, sub, seed
        self.main, self.subs, self.lists = [], [], 0

    def accept(self):
        while True:
            c, _ = self.sock.accept()
            c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            threading.Thread(target=self.serve, args=(c,), daemon=True).start()

    def serve(self, c):
        try:
            while self.one(c):
                pass
        except OSError:
            pass  # awl closed the connection, or was stopped
        except Exception as e:
            self.wrong = repr(e)
        c.close()

    def one(self, c):
        buf, first = b"", 0
        while True:
            got = c.recv(1 << 20)
            t = now()
            if not got:
                return False
            first, buf = first or t, buf + got
            head, sep, body = buf.partition(b"\r\n\r\n")
            m = re.search(rb"(?i)\ncontent-length: *(\d+)", head)
            if sep and len(body) >= (int(m.group(1)) if m else 0):
                break
        if head.split(b" ", 2)[1].endswith(b"/models"):
            self.lists += 1
            out = json.dumps({"object": "list", "data": [{"id": "script", "object": "model", "context_length": 200000}]})
            c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s" % (len(out), out.encode()))
            return True
        self.reply(c, {"first": first, "last": t, "bytes": len(body)}, MARK.encode() in body)
        return True

    def reply(self, c, r, is_main):
        log = self.main if is_main else self.subs
        k = len(log)
        log.append(r)
        if not is_main:
            step = self.sub
        elif k < len(self.steps):
            step = self.steps[k]
        else:
            step = {"text": "no more"}  # one request too many: the count is checked after the run
        if step.get("status"):
            time.sleep(0.003)
            r["done"] = now()
            c.sendall(b"HTTP/1.1 %d Busy\r\nContent-Length: 4\r\n\r\nbusy" % step["status"])
            return
        r["in"] = 1000 + k  # the token count awl writes into its record: shows which record is this request's

        def event(delta, finish=None):
            return {"id": "r%d" % k, "object": "chat.completion.chunk", "created": 1, "model": "script",
                    "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}

        def send(*events):
            p = b"".join(b"data: " + (e if isinstance(e, bytes) else json.dumps(e).encode()) + b"\n\n" for e in events)
            t = now()
            c.sendall(b"%x\r\n%s\r\n" % (len(p), p))
            return t

        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
        send(event({"role": "assistant", "content": ""}))  # a first event with no token: not awl's first token
        time.sleep((step.get("wait", 3) + part(self.seed + k)) / 1000)  # shifts all that follows
        r["token1"] = send(event({"reasoning_content": "thinking "}))
        time.sleep(0.0015)
        if step.get("calls"):
            r["token_n"] = send(event({"tool_calls": [
                {"index": i, "id": "call_%d_%d" % (k, i), "type": "function", "function": {"name": n, "arguments": json.dumps(a)}}
                for i, (n, a) in enumerate(step["calls"])]}))
        else:
            r["token_n"] = send(event({"content": step["text"]}))
        time.sleep(0.0025)
        send(event({}, "tool_calls" if step.get("calls") else "stop"),
             {"id": "u", "object": "chat.completion.chunk", "created": 1, "model": "script", "choices": [],
              "usage": {"prompt_tokens": r["in"], "completion_tokens": 20, "total_tokens": r["in"] + 20}}, b"[DONE]")
        time.sleep(0.0025)
        r["done"] = now()
        c.sendall(b"0\r\n\r\n")


# ---- one run of awl ----

def kids():
    """This process's descendants."""
    of = {}
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                with open("/proc/%s/stat" % p) as f:
                    of.setdefault(int(f.read().rpartition(")")[2].split()[1]), []).append(int(p))
            except OSError:
                pass  # it ended
    out, todo = [], [os.getpid()]
    while todo:
        new = of.get(todo.pop(), [])
        out, todo = out + new, todo + new
    return out


def reap():
    """Collect what has ended (this process is the subreaper of awl's orphans). False when no child is left."""
    try:
        while os.waitpid(-1, os.WNOHANG)[0]:
            pass
        return True
    except ChildProcessError:
        return False


def stamp_ms(text):
    d = datetime.datetime.strptime(text, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=datetime.timezone.utc)
    return round(d.timestamp() * 1000)


def command(us):
    """A command that stamps itself. $1 is this script's pid: only outside the sandbox does /proc have it."""
    return ("s=$EPOCHREALTIME; sleep %.6f; if [ -r /proc/%d/stat ]; then w=outside; else w=inside; fi; "
            "echo \"spans $s $EPOCHREALTIME $w\"" % (us / 1e6, os.getpid()))


class Run:
    """One `awl -p` run and everything seen of it, in ms of the monotonic clock."""

    def __init__(self, box, awl, srv, name, sandbox, steps, sub=None, seed=0):
        self.dir = os.path.join(box, "runs", name)
        self.srv, self.awl, self.steps, self.sandbox = srv, awl, steps, sandbox
        work, state = os.path.join(self.dir, "work"), os.path.join(self.dir, "state")
        for d in (work, state, os.path.join(self.dir, "home"), os.path.join(self.dir, "config")):
            os.makedirs(d)
        with open(os.path.join(work, "small.txt"), "w") as f:
            f.write("one short line\n" * 12)
        self.env = {"PATH": os.environ["PATH"], "HOME": os.path.join(self.dir, "home"), "LANG": "C.UTF-8", "XDG_STATE_HOME": state,
                    "XDG_CONFIG_HOME": os.path.join(self.dir, "config"), "AWL_URL": srv.url, "AWL_KEY": "", "AWL_MODE": "auto",
                    "AWL_SANDBOX": "on" if sandbox else "off"}
        srv.plan(steps, sub, seed)
        errf = os.path.join(self.dir, "stderr")
        with open(errf, "w") as err:
            off0 = wall_offset()
            self.t0 = now()
            p = subprocess.Popen([awl, "-p", MARK], cwd=work, env=self.env, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL, stderr=err, start_new_session=True)
        fd = os.pidfd_open(p.pid)
        ended = select.select([fd], [], [], 60)[0]
        self.t1 = now()
        os.close(fd)
        off1 = wall_offset()
        with open(errf) as f:
            self.said = f.read()[-1500:]
        if not ended:
            die("awl did not end within 60 s\n" + self.said)
        self.exit = p.wait()
        if abs(off1 - off0) > 0.5:
            die("the wall clock moved by %.2f ms against the monotonic one during a run: try again" % (off1 - off0))
        # wall clock to monotonic: the clock may be slewed a little, so the offset is taken between its two readings
        self.mono = lambda w: w - off0 - (off1 - off0) * min(1, max(0, (w - off0 - self.t0) / (self.t1 - self.t0)))
        self.requests, self.lists = list(srv.main), srv.lists
        self.files = {}
        for path in sorted(glob.glob(os.path.join(state, "awl", "sessions", "*.jsonl"))):
            with open(path) as f:
                lines = [json.loads(x) for x in f]
            self.files[path] = lines
        mains = [p for p, x in self.files.items() if "parent" not in x[0]]
        if len(mains) != 1:
            die("%d session files of one run\n%s" % (len(mains), self.said))
        self.path = mains[0]
        self.lines = self.files[self.path]

    def records(self, kind, lines=None):
        return [r for r in (lines or self.lines) if r.get("awl") == kind and "t" in r]

    def start(self, r):
        """The earliest moment the recorded start can stand for, on the monotonic clock; the latest is 1 ms later."""
        return self.mono(stamp_ms(r["t"]))

    def check(self):
        """The run did what this script says of it, or the script ends here."""
        def need(ok, what):
            if not ok:
                die("%s: %s\n%s" % (os.path.basename(self.dir), what, self.said))
        need(self.srv.wrong is None, "the server failed: %s" % self.srv.wrong)
        need(self.exit == 0, "awl ended with %d" % self.exit)
        need(self.lists == len(self.files), "the model list was asked for %d times by %d awl" % (self.lists, len(self.files)))
        need(len(self.requests) == len(self.steps), "%d requests came, %d expected" % (len(self.requests), len(self.steps)))
        req, end, start = self.records("request"), self.records("end"), self.records("start")
        need(len(req) == len(self.requests), "%d request records for %d requests" % (len(req), len(self.requests)))
        need(len(end) == 1 and end[0]["outcome"] == "done", "not one end record that says done")
        need(len(start) == 1 and start[0]["sandbox"] == ("on" if self.sandbox else "off"), "the sandbox is not as asked")
        for r, s in zip(req, self.requests):
            need(r.get("in") == s.get("in"), "a request record is not of the request beside it")
            need("done" in s, "a reply was not sent to its end")
            need("error" in r or "ttft_ms" in r, "a request record without ttft_ms")
        calls = [c for s in self.steps for c in s.get("calls", [])]
        tools = self.records("tool")
        need([t["tool"] for t in tools] == [n for n, _ in calls], "the tool records are not the calls that were asked for")
        need(all(t["status"] == "ok" for t in tools), "a call did not end well: %s" % [t["status"] for t in tools])
        self.cmds = []
        for i, x in enumerate(self.lines):
            if x.get("role") == "tool" and self.lines[i - 1].get("tool") == "bash":
                m = STAMPS.search(x["content"])
                need(m, "a command's own stamps are missing: " + x["content"][:200])
                need(m.group(5) == ("in" if self.sandbox else "out"), "a command ran %sside the sandbox" % m.group(5))
                a, b = (self.mono(int(m.group(i)) * 1000 + int(m.group(i + 1)) / 1000) for i in (1, 3))
                self.cmds.append((self.lines[i - 1], a, b))
        need(len(self.cmds) == sum(n == "bash" for n, _ in calls), "not every command left its stamps")
        # Whatever the outside clock saw of a span lies inside the span, or the map this script prints is wrong.
        # 0.2 ms: laying the wall clock on the monotonic one.
        spans = [(r, s["first"], s["done"]) for r, s in zip(req, self.requests)] + self.cmds
        for r, a, b in spans:
            need(self.start(r) <= a + 0.2 and b <= self.start(r) + r["ms"] + 2.2, "seen outside its span: %s, %.3f to %.3f ms after t"
                 % (json.dumps(r), a - self.start(r), b - self.start(r)))
        ran, ms = self.start(end[0]), end[0]["ms"]  # an end record's t is the run's end
        need(self.requests[-1]["done"] <= ran + 1.2 and ran <= self.t1 + 0.2 and self.t0 <= ran - ms + 1.2
             and ran - ms - 1.2 <= self.requests[0]["first"], "the end record is not of a run that ended at its t: %s" % json.dumps(end[0]))
        return self

    def log(self):
        """awl log's own sums for the session."""
        r = subprocess.run([self.awl, "log", "--json"], env=self.env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
        for x in r.stdout.splitlines():
            x = json.loads(x)
            if x.get("file") == self.path and x.get("other_ms") is not None:
                return x
        die("awl log gave no other_ms\n" + r.stdout[-500:] + r.stderr[-500:])


# ---- what is worked out of a run ----

def spans(run, out):
    """Each kind of span: (awl's number, the same stretch seen from outside)."""
    for r, s in zip(run.records("request"), run.requests):
        out.setdefault("ttft_ms", []).append((r["ttft_ms"], s["token1"] - s["first"]))
        out.setdefault("last_ms", []).append((r["last_ms"], s["token_n"] - s["first"]))
        out.setdefault("ms", []).append((r["ms"], s["done"] - s["first"]))
    for t, a, b in run.cmds:
        out.setdefault("tool", []).append((t["ms"], b - a))
    out.setdefault("end", []).append((run.records("end")[0]["ms"], run.requests[-1]["done"] - run.requests[0]["first"]))


def way(run, out):
    """The stretches from one reply's last byte to the next request's first, in order: {name: (cut numbers in it, values)}.
    Each is corrected for the cut."""
    req, cmds = run.records("request"), iter(run.cmds)
    for k in range(len(req) - 1):
        s, nxt = run.requests[k], run.requests[k + 1]
        at, parts = s["done"], []
        end = run.start(req[k]) + req[k]["ms"] + 1  # +1: half a ms for t, half for ms
        parts.append(("reply's last byte out -> request span ends", 2, end - at))
        for i in range(2):
            t, a, b = next(cmds)
            begin = run.start(t) + 0.5
            parts.append(("gap: %s ends -> tool span starts" % ("request span" if i == 0 else "tool span"), 3, begin - end))
            parts.append((BEFORE, 1, a - begin))
            end = begin + 0.5 + t["ms"]
            parts.append((AFTER, 2, end - b))
        begin = run.start(req[k + 1]) + 0.5
        parts.append(("gap: tool span ends -> next request span starts", 3, begin - end))
        parts.append(("request span starts -> its first byte is in", 1, nxt["first"] - begin))
        parts.append((TOGETHER, 0, sum(v for _, _, v in parts)))
        parts.append((ARRIVES, 0, nxt["last"] - nxt["first"]))
        for name, cuts, v in parts:
            out.setdefault(name, (cuts, []))[1].append(v)


def gaps(run):
    """Between one record and the next, read from the file as anyone would: t less the t + ms before it."""
    rec = [r for r in run.lines if r.get("awl") in ("request", "tool")]
    return [stamp_ms(b["t"]) - stamp_ms(a["t"]) - a["ms"] for a, b in zip(rec, rec[1:])]


def account(run):
    """Where one run's time is, from start to exit, by awl's records (corrected for the cut)."""
    req, tools, end = run.records("request"), run.records("tool"), run.records("end")[0]
    ran = run.start(end) + 0.5
    begin = ran - end["ms"] - 0.5
    first = run.start(req[0]) + 0.5
    last = run.start(req[-1]) + req[-1]["ms"] + 1
    model, tool = sum(r["ms"] + 0.5 for r in req), sum(t["ms"] + 0.5 for t in tools)
    n = len(req) + len(tools)
    return [("process start -> the run starts (reads settings, asks for the model list)", 2, begin - run.t0),
            ("the run starts -> first request span", 3, first - begin),
            ("request spans", len(req), model),
            ("tool spans", len(tools), tool),
            ("gaps between them", n, last - first - model - tool),
            ("last request span ends -> end record", 3, ran - last),
            ("end record -> exit", 1, run.t1 - ran)]


# ---- printing ----

def mean(xs):
    return sum(xs) / len(xs)


def pm(xs, cuts):
    """Mean and two standard errors. Each value has `cuts` cut numbers in it: no less is left than those must leave."""
    m, n = mean(xs), len(xs)
    var = max(cuts / 12, sum((x - m) ** 2 for x in xs) / max(1, n - 1))
    return "%8.2f +-%-6.2f" % (m, 2 * math.sqrt(var / n))


def machine():
    model = "unknown"
    with open("/proc/cpuinfo") as f:
        m = re.search(r"^(?:model name|Hardware)\s*: (.+)$", f.read(), re.M)
        if m:
            model = m.group(1)
    print("machine   %d cores, %s, %s %s" % (cores(), model, platform.system(), platform.release()))


def cores():
    return len(os.sched_getaffinity(0))


def busy():
    """CPU seconds: of the whole machine since boot, and of this script and all it ran."""
    with open("/proc/stat") as f:
        v = [int(x) for x in f.readline().split()[1:9]]
    return (sum(v) - v[3] - v[4]) / os.sysconf("SC_CLK_TCK"), sum(os.times()[:4])


def load(when):
    one = os.getloadavg()[0]
    print("load      %s: %.2f (mean of the last minute, %d cores)" % (when, one, cores()))
    return one


def report(arms, extra):
    for name, runs in arms:
        print("\n== %s ==" % name)
        if isinstance(runs, str):
            print("unknown: " + runs)
            continue
        s, w = {}, {}
        for r in runs:
            spans(r, s)
            way(r, w)
        print("\nEach span, mean in ms. awl: the number in the record. outside: the same stretch by the outside clock.\n"
              "larger by: awl less outside, corrected (+0.5). worst: the largest single awl less outside, as recorded.\n")
        print("%-15s%-52s%6s%9s%9s   %-15s%6s" % ("record", "outside clock, from -> to", "n", "awl", "outside", "larger by", "worst"))
        for key, rec, what in (("ttft_ms", "request ttft_ms", "request's first byte in -> first token out"),
                               ("last_ms", "request last_ms", "request's first byte in -> last token out"),
                               ("ms", "request ms", "request's first byte in -> reply's last byte out"),
                               ("tool", "tool ms (bash)", "command's first moment -> its last"),
                               ("end", "end ms", "first request's first byte -> last reply's last")):
            v = s[key]
            print("%-16s%-51s%6d%9.2f%9.2f%s%7.2f" % (rec, what, len(v), mean([a for a, _ in v]), mean([b for _, b in v]),
                                                     pm([a - b + 0.5 for a, b in v], 1), max(a - b for a, b in v)))
        print("\nFrom a reply's last byte to the next request's first byte, with two commands between: awl's own time, mean ms, corrected.\n"
              "The stretches follow each other; \"gap\" is time in no span, the others lie inside one. +- is two standard errors.\n" + BELOW)
        print("  %-54s%8s %-8s%7s" % ("", "mean", "+-", "median"))
        for k, (cuts, v) in w.items():
            middle = "%7.2f" % sorted(v)[len(v) // 2] if cuts < 3 else ""  # one gap is a whole number: no median
            print(("  %-54s%s%7s   %s" % (k, pm(v, cuts), middle, NOTES.get(k, ""))).rstrip())
        free = sum(sum(v) for k, (_, v) in w.items() if k.startswith("gap")) / len(w[TOGETHER][1])
        print("  %-54s%8.2f   %.0f%% of it; the rest is counted as model or tool time" % (
            "of \"together\", in no span", free, 100 * free / mean(w[TOGETHER][1])))
        wait = [w[BEFORE][1][i::2 * STEPS] for i in range(2 * STEPS)]  # by the command's place in its run
        print("  A run's first command came %.2f ms after its tool span's start, the later ones %.2f." % (mean(wait[0]), mean([mean(v) for v in wait[1:]])))
        print("\nOne run, from process start to exit, mean of %d runs in ms, corrected.\n%s" % (len(runs), BELOW))
        rows = [account(r) for r in runs]
        whole = mean([r.t1 - r.t0 for r in runs])
        for i, (label, cuts, _) in enumerate(rows[0]):
            v = [r[i][2] for r in rows]
            print("  %-76s%s%5.1f%%" % (label, pm(v, cuts), 100 * mean(v) / whole))
        none = whole - mean([r[2][2] + r[3][2] for r in rows])
        print("  %-76s%8.2f         %5.1f%%" % ("in no request or tool span", none, 100 * none / whole))
        print("  The shares belong to this script's short replies and commands: the longer those take, the smaller every other share.")
        g = [x for r in runs for x in gaps(r)]
        print("\nThe cut to whole ms. %d gaps read straight from the records: %s; mean %.2f, corrected %.2f."
              % (len(g), ", ".join("%d of %d ms" % (g.count(x), x) for x in sorted(set(g))[:6]) + (", longer ones" if len(set(g)) > 6 else ""),
                 mean(g), mean(g) - 0.5))
        neg = sum(x < 0 for x in g)
        print("Overlap: %s" % ("none seen in these gaps (one of under 2 ms can hide in the cut)." if not neg else
                               "%d spans start before the end of the one before them, up to %d ms." % (neg, -min(g))))
        logs = [r.log() for r in runs]
        for r, x in zip(runs, logs):
            want = (sum(q["ms"] for q in r.records("request")), sum(q["ms"] for q in r.records("tool")), r.records("end")[0]["ms"])
            if (x["model_ms"], x["tool_ms"], x["worked_ms"]) != want or x["other_ms"] != want[2] - want[0] - want[1]:
                die("awl log's sums are not those of the records: %s, %s" % (want, x))
        n = len(gaps(runs[0])) + 1
        other = mean([x["other_ms"] for x in logs])
        print("awl log, \"other\": %.1f ms a run = end ms less all spans' ms. Each of the %d spans lost 0 to 1 ms to the cut and other got it:\n"
              "about %.1f ms of it is that, %.1f ms is time in no span." % (other, n, (n - 1) / 2, other - (n - 1) / 2))
    print("\n== Cases of their own (one run each, sandbox off) ==\n")
    for x in extra:
        print("- " + x)
    print("\nUnknown, not measured here:")
    for what, why in LEFT_OUT:
        print("- %s: %s." % (what, why))


def cases(box, awl, srv):
    out = []
    done = {"text": "done"}
    r = Run(box, awl, srv, "retry", False, [{"status": 503}, done], seed=1).check()
    a, b = r.records("request")
    gap, seen = gaps(r)[0], r.requests[1]["first"] - r.requests[0]["done"]
    out.append("A retry (the server answers 503 once): %d ms between the two request records, %.2f by the server's clock. The wait is in no\n"
               "  span; awl log works it out as retry_ms %d. The failed request has its own record: ms %d." % (gap, seen, r.log()["retry_ms"], a["ms"]))
    n = 16  # awl takes at most this many calls of one reply
    r = Run(box, awl, srv, "reads", False, [{"calls": [("read", {"path": "small.txt"})] * n}, done], seed=2).check()
    seen = r.requests[1]["first"] - r.requests[0]["done"]
    out.append("%d reads of a small file in one reply: their ms add up to %d; the server saw %.2f ms from the reply's last byte to the next\n"
               "  request, all of awl's work between included. So the mean read took at most %.3f ms; how long any single one took is unknown." %
               (n, sum(t["ms"] for t in r.records("tool")), seen, seen / n))
    r = Run(box, awl, srv, "agents", False, [{"calls": [("agent", {"prompt": "one"}), ("agent", {"prompt": "two"})]}, done],
            sub={"text": "the answer", "wait": 200}, seed=3).check()
    subs = [r.records("request", x)[0] for p, x in r.files.items() if p != r.path]
    if len(subs) != 2 or len(srv.subs) != 2:
        die("%d subagents, 2 expected" % len(subs))
    t = r.records("tool")
    s = sorted((q["first"], q["done"]) for q in srv.subs)
    both = s[0][1] - s[1][0]
    out.append("Two subagents side by side: tool ms %d and %d (early %s), and in their own session files request ms %d and %d.\n"
               "  By the server's clock both were being answered at once for %.0f ms. So over several files the sums overlap: a subagent's\n"
               "  requests lie inside its parent's tool span, and beside those of its neighbour." %
               (t[0]["ms"], t[1]["ms"], ", ".join(str(x.get("early", "none")) for x in t), subs[0]["ms"], subs[1]["ms"], both))
    return out


def measure(o, box):
    awl = os.path.abspath(o.awl)
    if not os.access(awl, os.X_OK) or os.path.isdir(awl):
        die("no awl at %s: build it (zig build -Doptimize=ReleaseSmall) or name it" % awl)
    # a copy: a build that replaces the binary meanwhile does not change what is measured
    awl = shutil.copy(awl, os.path.join(box, "awl"))
    version = subprocess.run([awl, "--version"], env={"HOME": box, "PATH": os.environ["PATH"]}, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10)
    if version.returncode or not version.stdout.startswith("awl "):
        die("%s is not awl" % o.awl)
    machine()
    print("awl       %s, %d rounds" % (version.stdout.strip()[4:], o.rounds))
    before, b0 = load("at the start"), busy()
    if before > cores() / 4:
        print("WARNING   the machine is not quiet: do not use these numbers")
    sys.stdout.flush()
    t0 = time.monotonic()
    srv = Server()

    def steps(i):
        us = [8000 + 4000 * part(2 * STEPS * i + k) for k in range(2 * STEPS)]
        return [{"calls": [("bash", {"command": command(x)}) for x in us[k:k + 2]]} for k in range(0, 2 * STEPS, 2)] + [{"text": "done"}]

    arms = [("Commands without the sandbox (AWL_SANDBOX=off)", False, []), ("Commands in the sandbox (the default)", True, [])]
    why = None
    probe = Run(box, awl, srv, "probe", True, [{"calls": [("bash", {"command": command(1000)})]}, {"text": "done"}])
    ran = probe.records("tool")
    if ran and ran[0]["status"] in ("refused", "failed"):
        why = "the sandbox does not work here: " + next((x["content"] for x in probe.lines if x.get("role") == "tool"), "no reason given")[:300]
    else:
        probe.check()
    for i in range(-1, o.rounds):  # round -1 warms the file cache and is not counted
        for name, sandbox, runs in arms[::-1] if i % 2 else arms:
            if sandbox and why:
                continue
            r = Run(box, awl, srv, "%s-%d" % ("box" if sandbox else "bare", i), sandbox, steps(i), seed=(STEPS + 1) * i).check()
            if i >= 0:
                runs.append(r)
    extra = cases(box, awl, srv)
    took = time.monotonic() - t0
    reap()
    b1 = busy()
    report([(n, why if s and why else r) for n, s, r in arms], extra)
    others = max(0, (b1[0] - b0[0]) - (b1[1] - b0[1])) / took
    print("\nmeasured  in %.0f s; meanwhile other programs used %.2f of %d cores" % (took, others, cores()))
    after = load("at the end")
    if others > cores() / 10 or after > cores() / 2 or before > cores() / 4:
        print("WARNING   the machine was not quiet: do not use these numbers")


def tidy(box, old):
    """End whatever this run started and is still there, then remove the folder. old: the logs in /tmp from before the run."""
    for s in SIGNALS:
        signal.signal(s, signal.SIG_IGN)
    pids = set()
    end = time.monotonic() + 5
    while reap() and time.monotonic() < end:
        for p in kids():
            pids.add(p)
            try:
                os.kill(p, signal.SIGKILL)
            except OSError:
                pass  # it ended
        time.sleep(0.01)
    left = kids()
    # awl keeps a running command's output in /tmp, whatever TMPDIR is; one that was killed leaves it there. An older awl
    # may have had the same pid: what was there before this run, or is another user's, is not this run's.
    for f in {f for p in pids for f in glob.glob("/tmp/awl-%d-*.log" % p)} - old:
        try:
            if os.lstat(f).st_uid == os.getuid():
                os.unlink(f)
        except OSError:
            pass  # gone
    shutil.rmtree(box, ignore_errors=True)
    if left or os.path.exists(box):
        sys.exit("measure_spans: left behind: processes %s, folder %s" % (left, box if os.path.exists(box) else "none"))


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("awl", nargs="?", default="zig-out/bin/awl")
    p.add_argument("--rounds", type=int, default=10, help="runs of each kind (default 10)")
    o = p.parse_args()
    if sys.platform != "linux" or sys.version_info < (3, 9):
        die("needs Linux and Python 3.9 or later")
    if o.rounds < 1:
        die("--rounds is at least 1")
    if ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0):  # PR_SET_CHILD_SUBREAPER: what awl leaves behind comes here
        die("cannot become the parent of awl's orphans")
    gc.disable()  # no pause of Python's own inside a stamp
    old = set(glob.glob("/tmp/awl-*.log"))
    signal.pthread_sigmask(signal.SIG_BLOCK, SIGNALS)  # no folder that nobody removes
    box = tempfile.mkdtemp(prefix="awl-spans-")
    try:
        signal.pthread_sigmask(signal.SIG_UNBLOCK, SIGNALS)
        measure(o, box)
    finally:
        tidy(box, old)


if __name__ == "__main__":
    main()
