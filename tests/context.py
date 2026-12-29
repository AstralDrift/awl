#!/usr/bin/env python3
"""A burst of tool results never overfills the context: awl -p against fake_sse.py --window, which counts
each request's tokens and refuses one over its window. Usage: tests/context.py [path/to/awl] [part of a check's name]"""
import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
AWL = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/awl")
ONLY = sys.argv[2] if len(sys.argv) > 2 else ""
W = tempfile.mkdtemp(prefix="awl-context.")
TASK = "Port the parser. TASK-MARK"
UNKNOWN = "Bad request (code 17)."  # a refusal awl does not recognise
PROSE = "the quick brown fox jumps over the lazy dog and runs along the river bank until it is dark\n"


def lines(tag, size, dense=False):
    """`size` bytes of numbered lines, each naming its file: words, or a column of numbers."""
    out, n, i = [], 0, 0
    while n < size:
        s = f"{tag} {i:05} " + (f"{i * 7919 % 99991:05},{i * 104729 % 99989:05},{i * 31337 % 99971:05}" if dense else PROSE[:70]) + "\n"
        out.append(s)
        n += len(s)
        i += 1
    return "".join(out)[:size].rsplit("\n", 1)[0] + "\n"


def call(tool, **a):
    return {"name": tool, "arguments": a}


def text(m):
    c = m.get("content")
    return c if isinstance(c, str) else "\n".join(p.get("text") or "" for p in c or [])


def apart(m):
    """The messages with the reset's note, which goes at the end of the first one, as a message of its own."""
    task, at, note = text(m[0]).partition("\n\n[Context reset:")
    return [{"role": "user", "content": task}, {"role": "user", "content": at[2:] + note}, *m[1:]] if at else m


class Run:
    """One awl -p run in a folder of its own, against a server of its own."""

    def __init__(self, turns, window, reported=True, refuse=None, env=None, args=(), prompt=TASK, d=None, server=(), awl=None, times=1):
        self.d = d or tempfile.mkdtemp(dir=W)
        p = os.path.join(self.d, "p")
        if not d:
            os.mkdir(p)
            for i in range(16):
                open(f"{p}/r{i}.txt", "w").write(lines(f"r{i}", 63000))
                open(f"{p}/n{i}.txt", "w").write(lines(f"n{i}", 63000, True))
            for i in range(4):
                open(f"{p}/i{i}.png", "wb").write(PNG)
            open(f"{p}/like.txt", "w").write(LIKE)
            open(f"{p}/code.txt", "w").write("".join(f"    if (item_{i % 97}.len > limit) return error.TooLong; // see {i}\n" for i in range(1000)))
            open(f"{p}/log.txt", "w").write("".join(f"2026-12-23T11:{i % 60:02}:{i * 7 % 60:02}Z INFO worker[{i * 31 % 9973}] job {i:06} done in {i * 17 % 1009}ms\n" for i in range(900)))
            open(f"{p}/fill.txt", "w").write(PROSE * (60000 // len(PROSE)))
        n = len(os.listdir(self.d))
        script, log = f"{self.d}/script{n}.json", f"{self.d}/log{n}"
        json.dump(turns, open(script, "w"))
        a = [sys.executable, f"{HERE}/fake_sse.py", script, "--window", str(window), "--log", log, "--ctx", str(window if reported else 0), *server]
        srv = subprocess.Popen(a + (["--refuse", refuse] if refuse else []), stdout=subprocess.PIPE, text=True)
        e = {k: v for k, v in os.environ.items() if not k.startswith("AWL_")}
        e.update(AWL_URL=f"http://127.0.0.1:{srv.stdout.readline().strip()}", XDG_CONFIG_HOME="/nonexistent", HOME=self.d,
                 AWL_AGY="off", AWL_MODE="full", AWL_SANDBOX="off", **{"XDG_STATE_HOME": f"{self.d}/state", **(env or {})})
        try:
            for _ in range(times):  # the same server, each time a new session; the first to fail is the last
                r = subprocess.run([awl or AWL, *args, "-p", prompt], cwd=p, env=e, capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL)
                if r.returncode:
                    break
        finally:
            srv.kill()
        self.rc, self.out, self.err = r.returncode, r.stdout.strip(), r.stderr
        self.reqs = [json.loads(x) for x in open(log)] if os.path.exists(log) else []
        self.raw = [dict(q) for q in self.reqs]
        for q in self.reqs:
            q["messages"] = apart(q["messages"][1:])
        self.refused = sum(q["_refused"] for q in self.reqs)
        self.fresh = [i for i, q in enumerate(self.reqs) if len(q["messages"]) > 1 and text(q["messages"][1]).startswith("[Context reset:")
                      and (i == 0 or q["messages"][1:2] != self.reqs[i - 1]["messages"][1:2])]

    def tools(self, i):
        return [text(m) for m in self.reqs[i]["messages"] if m["role"] == "tool"]

    def answered(self):
        """Every call in every request has its result, in the order of the calls."""
        for q in self.reqs:
            m = q["messages"]
            for i, x in enumerate(m):
                ids = [c["id"] for c in x.get("tool_calls") or []]
                got = [y.get("tool_call_id") for y in m[i + 1:i + 1 + len(ids)]]
                assert ids == got, f"calls {ids}, results {got}"

    def facts(self):
        return f"rc={self.rc} out={self.out[-60:]!r} requests={len(self.reqs)} refused={self.refused} fresh={len(self.fresh)} largest={max([q['_tokens'] for q in self.reqs] or [0])}; {self.err.strip()[-200:]!r}"


START = [{"tool_calls": [call("write", path="made.txt", content="x\n"), call("todo", items=[{"text": "CHECK-ONE", "status": "doing"}])]}]
END = [{"tool_calls": [call("bash", command="echo after")]}, {"content": "all done"}]
base = 0  # tokens of the request after START
each = line = 0  # bytes in a request, by the count of --bpt 1: a read, a line it gives
opening = 0  # and the first one


def fill(window, share):
    """Turns that take the context to `share` of the window with plain reads."""
    left, turns = int((window * share - base) * 3.5), []
    while left > 1000:
        n = [min(left // len(PROSE), 640)]
        left -= n[0] * (len(PROSE) + 3) + 200
        while left > 60000 and len(n) < 4:
            n.append(640)
            left -= 640 * (len(PROSE) + 3) + 200
        turns.append({"tool_calls": [call("read", path="fill.txt", offset=1, limit=k) for k in n if k > 0]})
    return turns


def reads(n, kind="r"):
    return {"tool_calls": [call("read", path=f"{kind}{i}.txt", limit=2000) for i in range(n)]}


def kept(r):
    """The fresh context has the task, the checklist and the changed file."""
    assert r.fresh, "no fresh context"
    for i in r.fresh:
        m = r.reqs[i]["messages"]
        note = text(m[1])
        assert text(m[0]) == TASK, text(m[0])[:80]
        assert "Checklist (current):\n[>] CHECK-ONE" in note and "<modified-files>\nmade.txt\n</modified-files>" in note, note[:900]


def held(r):
    assert r.refused == 0, "refused"
    assert (r.rc, r.out.split("\n")[-1]) == (0, "all done"), "outcome"
    r.answered()


checks = []


def check(name):
    def deco(f):
        checks.append((name, f))
        return f
    return deco


def burst(name, window, calls, share=0.8, fits=False, **k):
    def f():
        r = Run(START + fill(window, share) + [calls] + END, window, **k)
        yield r
        held(r)
        if not fits:
            kept(r)
    checks.append((name, f))


for w, label in (32768, "32K"), (131072, "128K"), (524288, "512K"):
    for n in 1, 7, 16:
        burst(f"{label}: {n} reads of 63 KB at 80%", w, reads(n), fits=n == 1 and w > 32768)
    burst(f"{label}: 16 files of numbers at 80%", w, reads(16, "n"))
    burst(f"{label}: 16 commands at 80%", w, {"tool_calls": [call("bash", command=f"cat r{i}.txt") for i in range(16)]})
    burst(f"{label}: a refusal in other words", w, reads(16), refuse=UNKNOWN)


def deep(i, depth=8):
    """An object in an object, `depth` times."""
    return {f"{PROSE[i % 40:][:9].strip()}": deep(i + 1, depth - 1), "size": i} if depth else {"name": f"leaf {i}", "ok": True}


PADDED = {
    "JSON indented 8 levels deep": lambda i: json.dumps(deep(i), indent=4) + ",\n",
    "a log padded to columns": lambda i: f"{'2026-12-23 11:%02d:%02d' % (i // 60 % 60, i % 60):<24}{'INFO' if i % 5 else 'WARNING':<12}{'[worker]':<20}{PROSE[i % 40:][:i % 23 + 9]:<48}{i * 31 % 9973:>10}\n",
    "a table sqlite3 prints": lambda i: f"| {i:<8} | {PROSE[i % 40:][:i % 17 + 5]:<40} | {'open' if i % 3 else 'closed':<10} |\n+{'-' * 10}+{'-' * 42}+{'-' * 12}+\n",
}


@check("text that is mostly blanks or lines: 16 reads in one reply that take 128K from 15% to 80% are no reason for a fresh context")
def padded():
    w, probe = 131072, ("--words", "1")
    for kind, row in PADDED.items():
        d = tempfile.mkdtemp(dir=W)
        os.mkdir(f"{d}/p")
        k, n = 0, 0
        for size in 20000, None:  # a probe of 20,000 bytes a result says how many bytes take it to 80%
            for i in range(16):
                with open(f"{d}/p/t{i}.txt", "w") as f:
                    while f.tell() < (size or n):
                        k += 1
                        f.write(row(k))
            open(f"{d}/p/code.txt", "w").write("".join(f"    if (item.{PROSE[i % 40:][:5].strip()} > limit) return error.TooLong; // see {i}\n" for i in range(900)))
            turns = [{"tool_calls": [call("read", path="code.txt", limit=2000)]}, {"tool_calls": [call("read", path=f"t{i}.txt", limit=2000) for i in range(16)]}] + END
            r = Run(turns, 1 << 20 if size else w, d=d, server=probe)
            yield r
            a, b = (q["_tokens"] for q in r.reqs[1:3])
            n = min(62000, int((w * 0.8 - a) * 20000 / (b - a))) if size else 0
        held(r)
        assert 0.1 < a / w < 0.2 and b / w > 0.76, (kind, a / w, b / w)
        assert not r.fresh and "left out here" not in json.dumps(r.reqs[-1]["messages"]), (kind, a / w, b / w)


@check("the first reply of a run is a burst: what fits goes in, whole results first, and a call after it stays whole")
def first():
    r = Run([{"tool_calls": reads(4)["tool_calls"] + [call("bash", command="echo SMALL-ONE")]}] + END, 32768)
    yield r
    held(r)
    t = r.tools(1)
    assert t[0].startswith("1→r0 00000 the quick brown fox") and "left out here" not in t[0] and len(t[0]) > 63000, (len(t[0]), t[0][:60])
    assert all("left out here" in x for x in t[1:4]) and len(t[1]) < 20000 and max(len(t[2]), len(t[3])) < 1200, [len(x) for x in t]
    assert t[4].startswith("SMALL-ONE\n[time "), t[4]


@check("a burst after a new checklist in the same reply: the checklist is whole and the reads are in the fresh context")
def todo_first():
    items = [{"text": f"CHECK-ONE step {i} " + "x" * 60, "status": "doing" if i == 0 else "pending"} for i in range(30)]
    r = Run(START + fill(32768, 0.8) + [{"tool_calls": [call("todo", items=items)] + reads(4)["tool_calls"]}] + END, 32768)
    yield r
    held(r)
    t = r.tools(r.fresh[0])
    assert t[0].startswith("Checklist (current):\n[>] CHECK-ONE step 0 ") and t[0].count("CHECK-ONE step") == 30, t[0][:300]
    assert t[1].startswith("1→r0 00000 ") and len(t) == 5, [x[:40] for x in t]


@check("a part left out is where the result says: read there, it goes on with the next line")
def pointer():
    r = Run([reads(2), {"tool_calls": [call("read", path="$VIEW", offset="$CUT_OFFSET", limit="$CUT_LIMIT")]}] + END, 32768)
    yield r
    held(r)
    t = r.tools(1)
    i = next(i for i, x in enumerate(t) if "left out here" in x)
    head = t[i].split("\n[awl: ")[0].split("\n")[-1]
    n = int(re.search(rf"r{i} (\d{{5}}) ", head).group(1))
    back = r.tools(2)[-1].split("\n")[0]
    assert re.fullmatch(rf"\d+→(\d+→)?r{i} {n + 1:05} the quick .*", back), (head, back)


@check("the session file has every result whole")
def whole():
    r = Run([reads(16)] + END, 32768)
    yield r
    held(r)
    f = [os.path.join(p, x) for p, _, fs in os.walk(f"{r.d}/state") for x in fs if x.endswith(".jsonl")]
    t = [json.loads(x) for x in open(f[0])]
    got = [m["content"] for m in t if m.get("role") == "tool"][:16]
    for i, c in enumerate(got):
        assert re.sub(r"(?m)^\d+→", "", c).startswith(open(f"{r.d}/p/r{i}.txt").read()), (i, len(c))


@check("the figure after a result counts the results just added, and none is over the window")
def figure():
    r = Run([reads(1), {"tool_calls": [call("read", path="r1.txt", limit=100), call("read", path="r2.txt", limit=100)]}] + END, 131072)
    yield r
    held(r)
    f = [int(re.search(r"context (\d+)(k?) of 131k\]$", x).group(1)) for x in r.tools(2)]
    sent = [q["_tokens"] // 1000 for q in r.reqs]
    assert abs(f[0] - sent[1]) <= sent[1] / 10, (f, sent)
    assert f[1] < f[2] and abs(f[2] - sent[2]) <= sent[2] / 10, (f, sent)


@check("after a fresh context the figures are the fresh context's, and -c starts one again: the loaded history is not the fresh context's count")
def refigured():
    r = Run(START + fill(131072, 0.8) + [reads(16)] + END, 131072)
    yield r
    held(r)
    kept(r)
    i = r.fresh[0]
    f = [int(x) for t in r.tools(i) for x in re.findall(r"context (\d+)k of 131k\]$", t)]
    assert f == sorted(f) and r.reqs[i]["_tokens"] // 1000 <= f[-1] <= 131 * 85 // 100 + 1, (f, r.reqs[i]["_tokens"])
    r2 = Run([{"content": "all done"}], 131072, args=["-c"], prompt="second task", d=r.d)
    yield r2
    held(r2)
    assert r2.fresh == [0], r2.fresh


@check("the notice that room is tight comes once in a context, before its end, and not in a run with room")
def notice():
    small = [{"tool_calls": [call("read", path="fill.txt", offset=1, limit=90)]} for _ in range(12)]
    r = Run(START + fill(32768, 0.55) + small + END, 32768)
    yield r
    held(r)
    assert r.fresh, "no fresh context"
    last = r.reqs[r.fresh[0] - 1]["messages"]
    said = [text(m).count("[awl: the context is nearly full") for m in last if m["role"] == "tool"]
    assert sum(said) == 1, said
    assert not any("nearly full" in text(m) for m in r.reqs[r.fresh[0]]["messages"][:2])
    room = Run(START + small + END, 524288)
    yield room
    assert "nearly full" not in json.dumps(room.reqs), "said with room to spare"


@check("with room to spare every request is the one before and what is new, and nothing is cut or noted")
def ordinary():
    w = 524288
    r = Run(START + [reads(3), {"tool_calls": [call("read", path="n0.txt"), call("bash", command="cat r3.txt")]}, reads(2, "n")] + END, w)
    yield r
    held(r)
    m = [q["messages"] for q in r.reqs]
    assert len(m) == 6 and all(b[:len(a)] == a for a, b in zip(m, m[1:])), "an old message changed"
    said = json.dumps(m[-1])
    assert "left out here" not in said and "nearly full" not in said and "[Context reset:" not in said


@check("no window reported: the refusal names it, and only that one request is over it")
def unreported():
    w = 32768
    r = Run(START + fill(w, 0.8) + [reads(16), reads(16)] + END, w, reported=False)
    yield r
    assert (r.rc, r.out, r.refused) == (0, "all done", 1), "outcome"
    r.answered()
    kept(r)


@check("no window reported and none named in the refusal: the run goes on")
def unnamed():
    w = 131072
    r = Run(START + fill(w, 0.8) + [reads(16)] + END, w, reported=False, refuse="prompt is too long")
    yield r
    assert (r.rc, r.out) == (0, "all done") and 1 <= r.refused <= 3, "outcome"
    r.answered()
    kept(r)


@check("a history that is all numbers: every fresh context has room again")
def dense():
    w = 131072
    r = Run(START + [{"tool_calls": [call("read", path=f"n{i}.txt", limit=700)]} for i in list(range(16)) + list(range(8))] + END, w)
    yield r
    held(r)
    kept(r)
    assert len(r.fresh) >= 2 and all(r.reqs[i]["_tokens"] < w * 3 // 5 for i in r.fresh), [r.reqs[i]["_tokens"] for i in r.fresh]


@check("a resumed session of dense results over the window")
def resumed():
    a = Run([reads(4, "n"), {"content": "first done"}], 524288)
    yield a
    assert a.out == "first done", a.out
    r = Run(END, 131072, args=["-c"], prompt="second task", d=a.d)
    yield r
    held(r)
    assert "second task" in json.dumps(r.reqs[-1]["messages"])


@check("a session resumed, then a burst")
def resumed_burst():
    w = 131072
    a = Run(START + fill(w, 0.6) + [{"content": "first done"}], w)
    yield a
    r = Run([reads(16)] + END, w, args=["-c"], prompt="second task", d=a.d)
    yield r
    held(r)
    assert r.fresh and "Checklist (current):\n[>] CHECK-ONE" in text(r.reqs[r.fresh[0]]["messages"][1]), "no fresh context"
    assert "second task" in text(r.reqs[-1]["messages"][1]) or any(text(m) == "second task" for m in r.reqs[-1]["messages"])


def big_second(w, size, n=40, **k):
    """A second prompt of `size` bytes, then `n` commands of 4 KB; the server counts a token for 4 bytes."""
    a = Run([{"content": "first done"}], w, server=("--bpt", "4"))
    big = "BIG-START port it\n" + PROSE * ((size - 40) // len(PROSE)) + "BIG-END"
    turns = [{"tool_calls": [call("bash", command=f"seq {i}000 {i}800")]} for i in range(10, 10 + n)]
    return a, big, Run(turns + [{"content": "all done"}], w, args=["-c"], prompt=big, d=a.d, server=("--bpt", "4"), **k)


for w, size, most in (32768, 76000, 4), (20480, 60000, 6), (20480, 76000, 6), (32768, 40000, 4):  # 40 KB: under a third of the window
    def second(w=w, size=size, most=most):
        a, big, r = big_second(w, size)
        yield a
        yield r
        r.answered()
        n = r.err.count("fresh context: ")
        assert (r.rc, r.out) == (0, "all done") and r.refused <= (size > w * 7 // 2), "outcome"  # one refusal: it does not fit at all
        assert len(r.reqs) == 41 + r.refused and 1 <= n <= most, f"{n} resets"
        whole = size * 3 < w * 4
        for q in r.reqs[r.fresh[0]:]:
            said = [text(m) for m in q["messages"] if "BIG-START" in text(m)]
            assert len(said) == 1 and "BIG-END" in said[0], "the message is gone"
            if whole:
                assert big in said[0], "not carried whole"
            else:
                assert len(said[0]) < size // 2 and re.search(r"BIG-END\n\[awl: .* bytes long; all of it is in \S+/view-\d+\.txt lines \d+-\d+", said[0]), said[0][-300:]
    checks.append((f"a second prompt of {size // 1000} KB, window {w // 1024}K: few resets, and it stays", second))


for w, size, most, srv in (32768, 65000, 6, ("--bpt", "4")), (32768, 65000, 9, ("--words", "1")), (32768, 100000, 6, ("--bpt", "4")), (32768, 40000, 5, ("--bpt", "4")):
    def first_prompt(w=w, size=size, most=most, srv=srv):
        big = "BIG-START port it\n" + PROSE * ((size - 40) // len(PROSE)) + "BIG-END"
        look = {"tool_calls": [call("bash", command="grep -c '^the quick brown' $VIEW; grep -n '^BIG-START port it$' $VIEW; grep -n '^BIG-END$' $VIEW")]}
        r = Run([{"tool_calls": [call("bash", command=f"seq {i}000 {i}800")]} for i in range(10, 64)] + [look, {"content": "all done"}], w, prompt=big, server=srv)
        yield r
        held(r)
        n = r.err.count("fresh context: ")
        assert len(r.reqs) == 56 and 1 <= n <= most, f"{n} resets"
        for i, q in enumerate(r.reqs):
            said = text(q["messages"][0])
            if i < r.fresh[0] or size == 40000:
                assert said == big, "the prompt changed"
                continue
            m = re.search(r"BIG-END\n\[awl: this message is (\d+) bytes long; all of it is in \S+/view-\d+\.txt lines (\d+)-(\d+): read it there", said)
            assert m and said.startswith("BIG-START") and len(said) < size // 2 and int(m[1]) == len(big), said[-300:]
        if size != 40000:
            assert r.tools(-1)[-1].startswith(f"{big.count(PROSE)}\n{m[2]}:BIG-START port it\n{m[3]}:BIG-END\n"), r.tools(-1)[-1][:200]
    checks.append((f"a first prompt of {size // 1000} KB, window {w // 1024}K, {srv[0]}: few resets, and it stays", first_prompt))


@check("a second prompt that nearly fills the window: the file and the lines the note names hold all of it")
def big_whole():
    w = 32768
    a = Run([{"content": "first done"}], w, server=("--bpt", "4"))
    yield a
    big = "BIG-START port it\n" + "".join(f"line {i:05} of the paste\n" for i in range(3000)) + "BIG-END"
    look = {"tool_calls": [call("bash", command="grep -c 'of the paste$' $VIEW; grep -n '^BIG-START port it$' $VIEW; grep -n '^BIG-END$' $VIEW")]}
    r = Run([{"tool_calls": [call("bash", command=f"seq {i}000 {i}800")]} for i in range(10, 26)] + [look, {"content": "all done"}], w, args=["-c"], prompt=big, d=a.d, server=("--bpt", "4"))
    yield r
    held(r)
    said = next(text(m) for m in r.reqs[-1]["messages"] if "BIG-START" in text(m) and "BIG-END" in text(m))
    at, to = map(int, re.search(r"lines (\d+)-(\d+)", said.rsplit("BIG-END", 1)[1]).groups())
    got = r.tools(-1)[-1]
    assert got.startswith(f"3000\n{at}:BIG-START port it\n{to}:BIG-END\n"), (at, to, got[:200])


for state in "state", "it's $HOME/a state":
    def one_line(state=state):
        big = "BIG-START " + "".join(f"élan {i:05} of the paste, " for i in range(3350)) + "BIG-END"
        n = len(big.encode())
        turns = [{"tool_calls": [call("bash", command=f"seq {i}000 {i}800")]} for i in range(10, 16)]
        parts = [{"tool_calls": [call("bash", command=f"$NOTED+{at} | head -c 15100")]} for at in range(1, n, 15000)]
        r = Run(turns + parts + [{"content": "all done"}], 32768, prompt=big, server=("--bpt", "4"), env={"XDG_STATE_HOME": f"{tempfile.mkdtemp(dir=W)}/{state}"})
        yield r
        held(r)
        said = text(r.reqs[r.fresh[0]]["messages"][0])
        assert f"{n} bytes long" in said and re.search(r"use bash, sed -n '(\d+),\1p' .* \| tail -c \+1 \| head -c 15100, then tail -c \+15001, \+30001 ", said), said[-400:]
        got = b""
        for k in range(len(parts)):
            got = got[:k * 15000] + r.tools(len(turns) + 1 + k)[-1].rsplit("\n[time ", 1)[0].encode()[:15100]
        assert got.decode(errors="replace").strip() == big, f"{len(got)} of {n} bytes"
    checks.append((f"a first prompt of one 90 KB line, window 32K, sessions in {state}: the commands the note names give all of it", one_line))


@check("the final report after a burst at the step limit")
def report():
    w = 32768
    f = fill(w, 0.8)
    r = Run(START + f + [reads(16), {"content": "all done"}], w, env={"AWL_MAX_STEPS": str(len(f) + 2)})
    yield r
    assert r.refused == 0 and "all done" in r.out, "outcome"
    r.answered()


@check("16 fetches")
def fetches():
    w = 131072
    calls = {"tool_calls": [call("fetch", url=f"http://127.0.0.1:{web}/r{i}.txt") for i in range(16)]}
    r = Run(START + fill(w, 0.8) + [calls] + END, w)
    yield r
    held(r)
    kept(r)


@check("8 answers of an MCP server")
def mcp():
    w = 131072
    cfg = f"{W}/mcp.json"
    json.dump({"mcpServers": {"fx": {"command": sys.executable, "args": [f"{HERE}/fake_mcp.py"]}}}, open(cfg, "w"))
    calls = {"tool_calls": [call("fx__run", code=f"cat {files}/r{i}.txt") for i in range(8)]}
    r = Run(START + fill(w, 0.8) + [calls] + END, w, env={"AWL_MCP": cfg})
    yield r
    held(r)
    kept(r)
    assert any("r0 00000 the quick" in x for x in r.tools(r.fresh[0])), [x[:80] for x in r.tools(r.fresh[0])]


@check("4 subagents that answer at length")
def subagents():
    w = 32768
    calls = {"tool_calls": [call("agent", prompt=f"look {i}") for i in range(4)]}
    r = Run(START + fill(w, 0.8) + [calls] + [{"content": lines("answer", 50000)}] * 4 + END, w)
    yield r
    held(r)
    kept(r)
    assert any("answer 00000 the quick" in x for x in r.tools(r.fresh[0])), [x[:80] for x in r.tools(r.fresh[0])]


@check("a subagent's own burst")
def sub_burst():
    w = 32768
    r = Run([{"tool_calls": [call("agent", prompt="look")]}, reads(16), {"content": "seen"}] + END, w)
    yield r
    held(r)


@check("a background agent's long answer")
def background():
    w = 32768
    calls = {"tool_calls": [call("agent", prompt="look", background=True), call("bash", command="sleep 1")]}
    r = Run(START + fill(w, 0.8) + [calls, {"content": lines("answer", 50000, True), "delay": 2}, {"content": "waiting"}] + END, w)
    yield r
    held(r)
    kept(r)
    m = [text(x) for q in r.reqs for x in q["messages"] if text(x).startswith("[background agent 1 (")]
    assert m and "answer 00000 00000" in m[0] and "left out here" in m[0], (len(m), m[:1])


@check("the output of a background job, read when it is done")
def job():
    w = 32768
    calls = {"tool_calls": [call("bash", command="cat r0.txt r1.txt", background=True), call("bash", command="sleep 1")]}
    r = Run(START + fill(w, 0.8) + [calls] + [reads(16)] + END, w)
    yield r
    held(r)
    kept(r)


@check("a session that is not saved: a burst")
def compact():
    w = 131072
    r = Run(START + fill(w, 0.8) + [reads(16), {"content": "SUMMARY: the parser is half done, go on with the rest."}] + END, w, env={"XDG_STATE_HOME": "/dev/null"})
    yield r
    held(r)


def cut_parts(t):
    """A cut result's start, the bytes its note says are left out, and its end."""
    m = re.search(r"\[awl: (\d+) bytes of this result are left out here[^\n]*(?:\n|\Z)", t)
    assert m and t.count("left out here") == 1, t[-600:]
    return t[:m.start()], int(m.group(1)), t[m.end():]


KINDS = {"prose": ("fill.txt", 4.6), "code": ("code.txt", 3.6), "logs": ("log.txt", 2.6), "numbers": ("n0.txt", 2.1)}


def filled(window, share, kind, bpt, **k):
    """A session whose last request the server counted at about `share` of the window."""
    f = KINDS[kind][0]
    step = {"tool_calls": [call("read", path=f, offset=1, limit=250)]}
    probe = Run([step, step, {"content": "x"}], 1 << 20, server=("--bpt", str(bpt)))
    a, b = probe.reqs[1]["_tokens"], probe.reqs[2]["_tokens"]
    return Run([step] * (1 + int((window * share - a) / (b - a))) + [{"content": "first done"}], window, server=("--bpt", str(bpt)) + tuple(k.pop("server", ())), **k)


def resumed_as_is(kind, usage):
    def f():
        w, bpt = 131072, KINDS[kind][1]
        srv = ("--bpt", str(bpt)) + (() if usage else ("--usage", "0"))
        a = filled(w, 0.8 if usage else 0.7, kind, bpt, server=() if usage else ("--usage", "0"))
        yield a
        r = Run([{"content": "all done"}], w, args=["-c"], prompt="second task", d=a.d, server=srv)
        yield r
        assert (a.rc, r.rc, r.out, a.refused, r.refused) == (0, 0, "all done", 0, 0), "outcome"
        assert not a.fresh and not r.fresh, "a fresh context with room to spare"
        assert r.reqs[0]["_tokens"] > w * (0.75 if usage else 0.62), r.reqs[0]["_tokens"]
        assert r.reqs[0]["messages"][:len(a.reqs[-1]["messages"])] == a.reqs[-1]["messages"], "an old message changed"
    return f


for kind in KINDS:
    checks.append((f"-c at 80% of 128K goes on as it was: {kind}", resumed_as_is(kind, True)))
    checks.append((f"a server that sends no usage, 70% of 128K, then -c: no fresh context: {kind}", resumed_as_is(kind, False)))


@check("-c of a session with no count: prose at 60% goes on as it was; numbers past the window: refused, a fresh context, done")
def resumed_uncounted():
    w = 131072
    for kind, share, fresh in ("prose", 0.6, False), ("numbers", 0.93, False):
        a = filled(w * 2 if kind == "numbers" else w, share, kind, KINDS[kind][1], server=("--usage", "0"))
        yield a
        r = Run([{"content": "all done"}], w, args=["-c"], prompt="second task", d=a.d, server=("--bpt", str(KINDS[kind][1]), "--usage", "0"))
        yield r
        assert (r.rc, r.out) == (0, "all done") and r.refused <= 3, "outcome"
        assert bool(r.fresh) == (kind == "numbers"), kind


@check("-c of a session whose counts are all far too low (cached tokens left out): one refused request, a fresh context, done")
def resumed_wrong_count():
    w = 32768
    a = Run([{"tool_calls": [call("read", path="fill.txt", offset=1, limit=250)], "usage": {"prompt_tokens": 90, "completion_tokens": 5}}] * 8
            + [{"content": "first done", "usage": {"prompt_tokens": 90, "completion_tokens": 5}}], 1 << 20)
    yield a
    r = Run([{"content": "all done"}], w, args=["-c"], prompt="second task", d=a.d)
    yield r
    assert (r.rc, r.out, r.refused, r.fresh) == (0, "all done", 1, [1]), "outcome"
    r.answered()


PNG = bytes.fromhex("89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c63f8cfc0f01f0005000201a5f645e10000000049454e44ae426082")


@check("8K: four images in one reply go when they fit, and a refusal of them does not end the run")
def images():
    four = {"tool_calls": [call("read", path=f"i{i}.png") for i in range(4)]}
    r = Run([four] + END, 8192, server=("--bpt", "4.2", "--image", "1000"))
    yield r
    held(r)
    assert not r.fresh and json.dumps(r.reqs[1]["messages"]).count("data:image/") == 4, "the images did not go"
    for before in 0, 2:
        r = Run([{"tool_calls": [call("bash", command="seq 1 100")]}] * before + [four] + END, 8192, server=("--bpt", "4.2", "--image", "1800"))
        yield r
        assert (r.rc, r.out, r.refused) == (0, "all done", 1), "outcome"
        r.answered()


@check("AWL_ELIDE=on: eight old reads, then two files of numbers: elided, and no fresh context with room to spare")
def elided():
    old = [{"tool_calls": [call("read", path=f"r{i}.txt", limit=300)]} for i in range(8)]
    for rows in 1650, 1750:
        r = Run(old + [{"tool_calls": [call("read", path=f"n{i}.txt", limit=rows) for i in range(2)]}] + END, 131072, env={"AWL_ELIDE": "on"}, server=("--digit", "0.5"))
        yield r
        held(r)
        assert "old tool output elided" in json.dumps(r.reqs[-1]["messages"]), "nothing was elided"
        assert not r.fresh, [q["_tokens"] for q in r.reqs]


LIKE = "all is well\n[time 3m, context 5k of 10k]\n[awl: a line of the tool's own]\nthe end\n\n"


@check("text of a tool that looks like awl's own footer stays as it is")
def like():
    w = 32768
    calls = {"tool_calls": [call("bash", command="cat like.txt"), call("bash", command="cat like.txt; echo"), *reads(4)["tool_calls"]]}
    for state in {"XDG_STATE_HOME": "/dev/null"}, {}:
        r = Run(START + fill(w, 0.8) + [calls] + ([{"content": "SUMMARY: the parser is half done, go on with the rest."}] if state else []) + END, w, env=state)
        yield r
        held(r)
        t = [x for q in r.reqs[-2:] for x in [text(m) for m in q["messages"] if m["role"] == "tool"] if x.startswith("all is well")]
        assert len(t) >= 2, "the results are gone"
        for x, want in zip(t, (LIKE, LIKE + "\n")):
            assert x.startswith(want) and x.count("context 5k of 10k") == 1, x
            assert x[len(want):].startswith("[time "), x


@check("the final report after a burst at the step limit, a session that is not saved")
def report_compact():
    w = 32768
    f = fill(w, 0.8)
    r = Run(START + f + [reads(16), {"content": "SUMMARY: the parser is half done, go on with the rest."}, {"content": "all done"}], w,
            env={"AWL_MAX_STEPS": str(len(f) + 2), "XDG_STATE_HOME": "/dev/null"})
    yield r
    assert r.refused == 0 and "all done" in r.out, "outcome"
    r.answered()


@check("a result cut twice says how much is left out in all, and its end stays")
def cut_twice():
    r = Run([reads(4)] + END, 20000, reported=False, refuse="prompt is too long", server=("--bpt", "2.4"))
    yield r
    assert (r.rc, r.out, r.refused) == (0, "all done", 2), "outcome"
    f = next(os.path.join(p, x) for p, _, fs in os.walk(f"{r.d}/state") for x in fs if x.endswith(".jsonl"))
    whole = [m["content"] for m in map(json.loads, open(f)) if m.get("role") == "tool"]
    for was, now in zip(whole[:4], r.tools(-1)):
        was, now = (x[:x.rindex("[time ")] for x in (was, now))
        head, n, tail = cut_parts(now)
        assert (head and tail or not whole[0].startswith(was)) and was.startswith(head) and was.endswith(tail), (head[-80:], tail[:80])
        # awl ends the line it cuts: at a line's very end that newline is its own, and the result's is among those left out
        extra = len(head.encode()) + n + len(tail.encode()) - len(was.encode())
        assert extra == 0 or extra == 1 and head.endswith("\n"), (len(was.encode()), len(head.encode()), n, len(tail.encode()))


def nearly(window, share, bpt, srv=(), high=None, **k):
    """A run whose last request is at `share` of the window by the server's count, in steps of 5% of it. The count of turn `high` is three times too high."""
    want, turns = window * share * bpt - opening - 2 * each, []
    while want > each:
        step = min(window * 0.05 * bpt, want)
        want -= step
        n = []
        while step > each + line:
            n.append(min(640, int((step - each) / line)))
            step -= each + n[-1] * line
        turns.append({"tool_calls": [call("read", path="fill.txt", offset=1, limit=x) for x in n]} if n else {"tool_calls": [call("bash", command="true")]})
    if high:
        turns[high]["usage"] = {"prompt_tokens": 3 * int((opening + 2 * each) / bpt + window * 0.05 * high), "completion_tokens": 10}
    return Run(turns + END, window, server=("--bpt", str(bpt), "--strict", "1", *srv), **k)


def caps(w, bpt):
    def f():
        for share in (0.75, 0.80, 0.835) if bpt < 12 else (0.75, 0.80):  # a step of so sparse a text is estimated too high: a fresh context a step early
            r = nearly(w, share, bpt)
            yield r
            held(r)
            q = r.reqs[-1]
            assert not r.fresh and abs(q["_tokens"] / w - share) < 0.012, (share, q["_tokens"] / w)
            left = w - q["_tokens"]
            assert min(left, 65536) - 400 <= q["max_tokens"] <= left, (share, left, q["max_tokens"])
    return f


for w, label in (32768, "32K"), (131072, "128K"), (524288, "512K"):
    for bpt in 2, 3, 4, 5, 12:
        checks.append((f"max_tokens is the room left at 75, 80 and 84% of {label}, {bpt} bytes a token" if bpt < 12 else f"a sparse count is a count: no fresh context at 75 and 80% of {label}, max_tokens is the room left", caps(w, bpt)))


@check("one count three times too high early on does not lower a later reset: 32K, 128K, 512K")
def one_too_high():
    for w in 32768, 131072, 524288:
        r = nearly(w, 2, 4, high=2 if w == 32768 else 3)  # in 32K, three times the count of turn 3 is at the limit already
        yield r
        held(r)
        ends = [a["_tokens"] / w for a, b in zip(r.reqs, r.reqs[1:]) if b["_tokens"] < a["_tokens"]]
        assert len(ends) >= 2 and min(ends) > 0.8 and min(q["max_tokens"] for q in r.reqs) >= w // 16, (w, ends)


@check("max_tokens: never too small for a reply, a fresh context comes first; AWL_MAX_TOKENS and AWL_BUDGET_TOKENS limit it")
def least():
    small = [{"tool_calls": [call("read", path="fill.txt", offset=1, limit=30)]} for _ in range(60)]
    for w, need in (8192, 1024), (32768, 2048), (65536, 4096):
        for bpt in "2.2", "4.5":
            r = Run(small + END, w, server=("--bpt", bpt, "--strict", "1"), env={"AWL_RESET_AT": "95"})
            yield r
            held(r)
            assert min(q["max_tokens"] for q in r.reqs) >= need, (w, bpt, [q["max_tokens"] for q in r.reqs])
            assert r.fresh or w * float(bpt) > 180000, (w, bpt)
    r = nearly(32768, 0.8, 4, env={"AWL_MAX_TOKENS": "3000"})
    yield r
    held(r)
    assert {q["max_tokens"] for q in r.reqs} == {3000}, [q["max_tokens"] for q in r.reqs]
    r = Run(small[:2] + END, 131072, env={"AWL_BUDGET_TOKENS": "40000"})
    yield r
    assert r.out == "all done" and all(q["max_tokens"] < 12000 for q in r.reqs), [q["max_tokens"] for q in r.reqs]


VLLM = "This model's maximum context length is {window} tokens and your request has {n} input tokens."
VLLM_16 = "You passed {cut} input tokens and requested {m} output tokens. However, the model's context length is only {window} tokens."
VLLM_18 = "This model's maximum context length is {window} tokens. However, you requested {m} output tokens and your prompt contains at least {cut} input tokens."
SGLANG = "Requested token count exceeds the model's maximum context length of {window} tokens. You requested a total of more tokens: {n} tokens from the input messages and {m} tokens for the completion."


def refused_once(r):
    """The run ends well, and no request is refused twice in a row."""
    assert (r.rc, r.out) == (0, "all done"), "outcome"
    r.answered()
    assert not any(a["_refused"] and b["_refused"] for a, b in zip(r.reqs, r.reqs[1:])), "refused twice in a row"


def stepwise(n, dense, size=9000):
    """A folder of `n` files, and turns that read one after the other."""
    d = tempfile.mkdtemp(dir=W)
    os.mkdir(f"{d}/p")
    for i in range(n):
        open(f"{d}/p/s{i}.txt", "w").write(("ACGTTGCAAC" * 10 + "\n") * (size // 101) if dense else lines(f"s{i}", size))
    return d, [{"tool_calls": [call("read", path=f"s{i}.txt", limit=2000)]} for i in range(n)] + [{"content": "all done"}]


@check("a refusal that only concerns max_tokens: asked again for less, and no fresh context")
def cap_refused():
    w = 65536
    d, turns = stepwise(30, True)
    for refuse in VLLM, VLLM_16, VLLM_18, "This model's maximum context length is {window} tokens.":
        r = Run(turns, w, refuse=refuse, d=d, server=("--digit", "0.8", "--strict", "1"))
        yield r
        refused_once(r)
        assert r.refused, "nothing was refused"
        for q, b in zip(r.reqs, r.reqs[1:]):
            if q["_refused"] and q["_tokens"] < w * 0.7:
                assert q["messages"] == b["messages"] and b["max_tokens"] == (w - q["_tokens"] - 64 if refuse == VLLM else 4096), (q["_tokens"], b["max_tokens"])
        assert all(r.reqs[i - 1]["_tokens"] > w * 0.7 for i in r.fresh), [r.reqs[i - 1]["_tokens"] for i in r.fresh]


@check("one long prompt that leaves less than the least reply: awl asks for what is left, before and after a small step")
def little_left():
    step = {"tool_calls": [call("bash", command="seq 60")]}
    for w in 8192, 32768, 65536:
        least = max(1024, w // 16)
        empty = Run([{"content": "all done"}], w)
        yield empty
        for refuse in SGLANG, VLLM:
            for turns, left in ([{"content": "all done"}], least // 2), ([step, {"content": "all done"}], least + 100):
                r = Run(turns, w, refuse=refuse, server=("--strict", "1"), prompt="7" * (w - empty.reqs[0]["_tokens"] - 64 - left))
                yield r
                assert (r.rc, r.out) == (0, "all done"), "outcome"
                last = r.reqs[-1]
                assert not r.fresh and 0 < last["max_tokens"] == w - last["_tokens"] - 64 < least, (last["_tokens"], last["max_tokens"])
                assert len(r.reqs) == 2 or len(turns) == 2 and len(r.reqs) <= 5, [(q["_tokens"], q["max_tokens"], q["_refused"]) for q in r.reqs]


def one_opening(r):
    """The run ends well where roles must take turns, and each request starts as the first one did: the system prompt, the tools and the task's text."""
    assert (r.rc, r.out.split("\n")[-1]) == (0, "all done"), "outcome"
    r.answered()
    for raw in r.raw:
        m = raw["messages"]
        assert raw["tools"] == r.raw[0]["tools"] and m[0] == r.raw[0]["messages"][0], "the start changed"
        assert m[1]["content"].startswith(TASK) and [x["role"] for x in m[1:3]] != ["user", "user"], [x["role"] for x in m[:4]]


ALTERNATE = ("--alternate", "1")
SUMMARY = {"content": "SUMMARY: the parser is half done, go on with the rest."}


@check("a template whose roles must take turns: three fresh contexts in a run, and one in a resumed session")
def alternating():
    w = 32768
    r = Run(START + (fill(w, 0.8) + [reads(7)]) * 3 + END, w, server=ALTERNATE)
    yield r
    one_opening(r)
    held(r)
    kept(r)
    assert r.err.count("fresh context:") >= 3 and all(text(r.reqs[i]["messages"][0]) == TASK for i in r.fresh), "outcome"
    a = Run([reads(4)] * 3 + [{"content": "first done"}], 131072, server=ALTERNATE)
    yield a
    r = Run([{"content": "all done"}], w, args=["-c"], prompt="second task", d=a.d, server=ALTERNATE)
    yield r
    one_opening(r)
    assert r.fresh == [0] and "second task" in json.dumps(r.reqs[0]["messages"]), "no fresh context"


@check("a template whose roles must take turns: a summary, and a fresh context that keeps no reply before the final report")
def alternating_alone():
    w = 32768
    for state in {}, {"XDG_STATE_HOME": "/dev/null"}:
        more = [SUMMARY] if state else []
        if state:
            r = Run(START + fill(w, 0.8) + [reads(7)] + more + END, w, server=ALTERNATE, env=state)
            yield r
            assert (r.rc, r.out) == (0, "all done") and "[Earlier work, summarized" in r.raw[-1]["messages"][1]["content"], "outcome"
        r = Run([{"tool_calls": [call("bash", command="echo hi")]}, {"tool_calls": [call("write", path="big.txt", content=lines("w", 60000))], "usage": {"prompt_tokens": w, "completion_tokens": 9}}] + more + [{"content": "all done"}], w, server=ALTERNATE, env={**state, "AWL_MAX_STEPS": "2"})
        yield r
        last = r.raw[-1]["messages"]
        assert "all done" in r.out and [x["role"] for x in last] == ["system", "user"], [x["role"] for x in last]
        said = [last[1]["content"].find(x) for x in (TASK, SUMMARY["content"] if state else "[Context reset:", "[awl: the step limit is reached")]
        assert said[0] == 0 < said[1] < said[2], said


@check("no usage and no window listed: one refusal of max_tokens does not raise the estimate")
def cap_refused_uncounted():
    d, turns = stepwise(25, False, 6000)
    r = Run(turns, 65536, reported=False, d=d, refuse=VLLM, server=("--words", "1", "--strict", "1", "--usage", "0"), env={"AWL_MAX_TOKENS": "64000"})
    yield r
    refused_once(r)
    assert r.refused == 1 and not r.fresh, "outcome"
    for shown, real in footers(r):
        assert real * 0.7 < shown < real * 1.6, (shown, real)


@check("a window that becomes smaller in a run is learned from the first prompt it refuses")
def shrinks():
    d, turns = stepwise(25, False)
    r = Run(turns, 131072, d=d, server=("--words", "1", "--strict", "1", "--shrink", "16,24576"))
    yield r
    assert (r.rc, r.out) == (0, "all done") and r.refused <= 2, "outcome"
    r.answered()
    assert r.err.count("the server says its context window is 24576 tokens; awl keeps to that now") == 1, r.err
    assert " of 24k]" in r.tools(-1)[-1], r.tools(-1)[-1][-80:]


@check("8 dense reads in one reply, cut twice: every result ends with its whole last line")
def cut_twice_footer():
    d, turns = stepwise(8, True, 60000)
    for w in 32768, 65536:
        r = Run([{"tool_calls": [c for t in turns[:-1] for c in t["tool_calls"]]}, turns[-1]], w, d=d, refuse=VLLM, server=("--strict", "1"))
        yield r
        assert (r.rc, r.out) == (0, "all done") and r.refused, "outcome"
        r.answered()
        for q in r.reqs[1:]:
            for x in [text(m) for m in q["messages"] if m["role"] == "tool"]:
                assert "\0" not in x and x.count("[time ") == 1 and re.search(r"\n\[time [^\n]*, context \d+k? of \d+k\]$", x), x[-120:]


@check("max_tokens of a server that sends no usage: at 70% there is still room for a reply")
def uncounted_cap():
    r = nearly(131072, 0.7, 4.5, env={})
    yield r
    a = r.reqs[-1]["max_tokens"]
    r = filled(131072, 0.7, "prose", 4.6, server=("--usage", "0", "--strict", "1"))
    yield r
    assert r.rc == 0 and not r.refused and not r.fresh, "outcome"
    assert a > 30000 and min(q["max_tokens"] for q in r.reqs) >= 4096, (a, [q["max_tokens"] for q in r.reqs])


def footers(r):
    """For each request with tool results: the context figure after its last one, and the tokens the server counted."""
    out = []
    for i, q in enumerate(r.reqs):
        f = re.search(r"context (\d+)(k?) of ", (r.tools(i) or [""])[-1][-60:])
        if f and q["messages"][-1]["role"] == "tool":
            out.append((int(f.group(1)) * (1000 if f.group(2) else 1), q["_tokens"]))
    return out


def long_session(n, counted):
    def f():
        w = 1 << 21
        a = Run([{"content": "first done"}], w, server=("--bpt", "4.2"))
        yield a
        path = next(os.path.join(p, x) for p, _, fs in os.walk(f"{a.d}/state") for x in fs if x.endswith(".jsonl"))
        with open(path, "a") as o:
            for i in range(2, n):  # the last hundred are long: most of the text is past the index
                role = "assistant" if i % 2 else "user"
                body = f"m{i} " + (PROSE * 60 if i >= n - 100 else "ok")
                o.write(json.dumps({"role": role, "content": body}, separators=(",", ":")) + "\n")
        r = Run(END, w, args=["-c"], prompt="go", d=a.d, server=("--bpt", "4.2") + (() if counted else ("--usage", "0")))
        yield r
        held(r)
        m = [text(x) for x in r.reqs[0]["messages"]]
        assert len(m) == n + 1 and m[-1] == "go" and all(m[i].startswith(f"m{i} ") for i in range(2, n)), (len(m), m[-1][:40])
        for shown, real in footers(r):
            assert 0.95 * real < shown < 1.3 * real, (shown, real)
    return f


for n in 16383, 16384, 16385, 20000:
    for counted in True, False:
        checks.append((f"-c of a session of {n} messages: all go, and all are counted ({'usage' if counted else 'no usage'})", long_session(n, counted)))


@check("-c with another model: the old model's count is not this one's, back with the old one it is")
def other_model():
    w = 131072
    step = {"tool_calls": [call("read", path="fill.txt", offset=1, limit=250)]}
    srv = "--bpt", "2.2"
    probe = Run([step, step, {"content": "x"}], 1 << 20, server=srv)
    x, y = probe.reqs[1]["_tokens"], probe.reqs[2]["_tokens"]
    steps = 1 + int((w * 0.84 - x) / (y - x))
    a = Run([step] * steps + [{"content": "first done " + PROSE * 100, "usage": {"prompt_tokens": x + (y - x) * (steps - 1), "completion_tokens": 4500}}], w, server=srv, env={"AWL_MODEL": "a", "AWL_CTX": str(w)})
    yield a
    assert not a.fresh and a.rc == 0, "the first run"
    kept = os.path.join(a.d, "copy")
    shutil.copytree(f"{a.d}/state", kept)
    b = Run([{"content": "all done"}], w, args=["-c"], prompt="second task", d=a.d, server=("--bpt", "4.4"), env={"AWL_MODEL": "b", "AWL_CTX": str(w)})
    yield b
    held(b)
    assert not b.fresh and 0.4 < b.reqs[0]["_tokens"] / w < 0.5, "a fresh context with half the window free"
    shutil.rmtree(f"{a.d}/state")
    os.rename(kept, f"{a.d}/state")
    c = Run([{"content": "all done"}], w, args=["-c"], prompt="second task", d=a.d, server=srv, env={"AWL_MODEL": "a", "AWL_CTX": str(w)})
    yield c
    held(c)
    assert c.fresh == [0], "the model's own count was not used"


def cached_out(w, bpt, kind):
    def f():
        f = KINDS[kind][0]
        n = int(w * 0.06 * (bpt or 2) / (len(PROSE) if kind == "prose" else 40))
        steps = [{"tool_calls": [call("read", path=f, offset=1, limit=max(1, min(n, 600)))]} for _ in range(60)]
        steps[20:20] = [reads(4)]
        r = Run(steps + END, w, server=(*(("--bpt", str(bpt)) if bpt else ()), "--usage", "new"))
        yield r
        assert (r.rc, r.out) == (0, "all done") and len(r.fresh) >= 2, "outcome"
        r.answered()
        assert all(text(q["messages"][0]) == TASK for q in r.reqs), "the task is lost"
        assert not any(a["_refused"] and b["_refused"] for a, b in zip(r.reqs, r.reqs[1:])), "refused twice in a row"
    return f


for w, label in (32768, "32K"), (131072, "128K"):
    for kind, bpt in ("prose", 4.6), ("prose", 3), ("code", 2.1), ("numbers", 0):
        checks.append((f"{label}, a server that leaves cached tokens out: the run finishes, one refused request at most before each recovery ({kind}, {f'{bpt} bytes a token' if bpt else 'a digit a token'})", cached_out(w, bpt, kind)))


@check("-c of a session whose server leaves cached tokens out")
def resumed_cached_out():
    w = 131072
    for share, fresh in (0.6, False), (0.84, True):
        step = {"tool_calls": [call("read", path="fill.txt", offset=1, limit=250)]}
        a = Run([step] * int(w * share * 4.4 / (250 * (len(PROSE) + 3))) + [{"content": "first done"}], 1 << 20, server=("--bpt", "4.4", "--usage", "new"))
        yield a
        r = Run([reads(4)] + END, w, args=["-c"], prompt="second task", d=a.d, server=("--bpt", "4.4", "--usage", "new"))
        yield r
        held(r)
        assert bool(r.fresh) >= fresh and (fresh or r.reqs[0]["_tokens"] > w / 2), (share, r.fresh)


@check("a new run on a server that leaves cached tokens out and counts max_tokens: no request is refused")
def warm_strict():
    for w in 16384, 32768, 65536:
        steps = [{"tool_calls": [call("bash", command=f"echo step {i}")]} for i in range(5)] + [{"content": "all done"}]
        r = Run(steps * 3, w, server=("--usage", "new", "--strict", "1"), times=3)
        yield r
        assert (r.rc, r.out) == (0, "all done"), "outcome"
        r.answered()
        assert not r.refused and len(r.reqs) == 18 and not r.fresh, "a request refused, or messages dropped"


@check("a server that calls every request too long and names no window: one request, not the same one again")
def always_too_long():
    r = Run([{"content": "never"}], 100, reported=False, refuse="prompt is too long")
    yield r
    assert r.rc == 1 and len(r.reqs) == 1, "asked again"


@check("many small images: max_tokens stays near the room left")
def small_images():
    w = 32768
    r = Run([{"tool_calls": [call("read", path=f"i{i % 4}.png") for i in range(8)]}] * 3 + END, w, server=("--image", "64"))
    yield r
    held(r)
    q = r.reqs[-1]
    assert q["max_tokens"] > (w - q["_tokens"]) * 0.7, (q["_tokens"], q["max_tokens"])


@check("a template that drops old thinking: the count falls with the next prompt, and it is the one that holds")
def dropped_thinking():
    w = 131072
    a = Run([{"reasoning": PROSE * 60, "tool_calls": [call("bash", command=f"echo {i}")]} for i in range(40)] + [{"content": "first done"}], w)
    yield a
    assert not a.fresh and a.reqs[-1]["_tokens"] > w / 2, "the first run"
    n = a.reqs[0]["_tokens"] + 6000
    r = Run([{"tool_calls": [call("bash", command="echo x")], "usage": {"prompt_tokens": n, "completion_tokens": 20}}, {"content": "all done", "usage": {"prompt_tokens": n + 60, "completion_tokens": 5}}], w, args=["-c"], prompt="second task", d=a.d)
    yield r
    held(r)
    assert not r.fresh and n * 0.95 < footers(r)[-1][0] < n * 1.1, (n, footers(r))


@check("max_tokens of a server that sends its usage sometimes: near the room left")
def sometimes():
    w = 131072
    r = nearly(w, 0.81, 4.5, srv=("--usage", "some"))
    yield r
    held(r)
    q = r.reqs[-1]
    left = w - q["_tokens"]
    assert not r.fresh and left * 0.6 < q["max_tokens"] <= left, (left, q["max_tokens"])


@check("the final report after a burst, no usage from the server: a refusal of its request makes room")
def report_uncounted():
    for w in 32768, 131072:
        for state in {}, {"XDG_STATE_HOME": "/dev/null"}:
            turns = START + [reads(16, "n")] + ([{"content": "SUMMARY: the parser is half done, go on with the rest."}] if state else []) + [{"content": "all done"}]
            r = Run(turns, w, env={**state, "AWL_MAX_STEPS": "2"}, server=("--usage", "0"))
            yield r
            assert "all done" in r.out and r.refused <= 3, "outcome"
            r.answered()
            assert "the step limit is reached" in text(r.reqs[-1]["messages"][-1]), text(r.reqs[-1]["messages"][-1])[:200]

def one(c):
    name, f = c
    runs = []
    try:
        for r in f():
            runs.append(r)
        return name, None, runs
    except AssertionError as e:
        return name, str(e)[:600] + " | " + " || ".join(r.facts() for r in runs), runs
    except Exception as e:
        return name, f"{type(e).__name__}: {e}"[:600] + " | " + " || ".join(r.facts() for r in runs), runs


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass


try:
    probe = Run(START + [{"content": "x"}], 524288)
    base = probe.reqs[-1]["_tokens"]
    files = f"{probe.d}/p"
    probe = Run([{"tool_calls": [call("read", path="fill.txt", offset=1, limit=n)]} for n in (100, 400)] + [{"content": "x"}], 1 << 20, server=("--bpt", "1"))
    opening, one_read, two = (q["_tokens"] for q in probe.reqs)
    line = (two - 2 * one_read + opening) / 300
    each = one_read - opening - 100 * line
    os.chdir(files)
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Quiet)
    web = httpd.server_port
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    todo = [c for c in checks if ONLY in c[0]]
    bad = 0
    with ThreadPoolExecutor(3) as ex:
        for name, why, runs in ex.map(one, todo):
            bad += why is not None
            print(f"ok   {name}" if why is None else f"FAIL {name}: {why}", flush=True)
            if os.environ.get("CONTEXT_FACTS") and why is None:
                print("     " + " || ".join(r.facts() for r in runs))
    print(f"context: {len(todo) - bad} passed, {bad} failed")
finally:
    os.chdir("/")
    shutil.rmtree(W, ignore_errors=True)
sys.exit(1 if bad else 0)
