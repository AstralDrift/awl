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


class Run:
    """One awl -p run in a folder of its own, against a server of its own."""

    def __init__(self, turns, window, reported=True, refuse=None, env=None, args=(), prompt=TASK, d=None):
        self.d = d or tempfile.mkdtemp(dir=W)
        p = os.path.join(self.d, "p")
        if not d:
            os.mkdir(p)
            for i in range(16):
                open(f"{p}/r{i}.txt", "w").write(lines(f"r{i}", 63000))
                open(f"{p}/n{i}.txt", "w").write(lines(f"n{i}", 63000, True))
            open(f"{p}/fill.txt", "w").write(PROSE * (60000 // len(PROSE)))
        n = len(os.listdir(self.d))
        script, log = f"{self.d}/script{n}.json", f"{self.d}/log{n}"
        json.dump(turns, open(script, "w"))
        a = [sys.executable, f"{HERE}/fake_sse.py", script, "--window", str(window), "--log", log, "--ctx", str(window if reported else 0)]
        srv = subprocess.Popen(a + (["--refuse", refuse] if refuse else []), stdout=subprocess.PIPE, text=True)
        e = {k: v for k, v in os.environ.items() if not k.startswith("AWL_")}
        e.update(AWL_URL=f"http://127.0.0.1:{srv.stdout.readline().strip()}", XDG_STATE_HOME=f"{self.d}/state", XDG_CONFIG_HOME="/nonexistent",
                 AWL_AGY="off", AWL_MODE="full", AWL_SANDBOX="off", **(env or {}))
        try:
            r = subprocess.run([AWL, *args, "-p", prompt], cwd=p, env=e, capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL)
        finally:
            srv.kill()
        self.rc, self.out, self.err = r.returncode, r.stdout.strip(), r.stderr
        self.reqs = [json.loads(x) for x in open(log)] if os.path.exists(log) else []
        for q in self.reqs:
            q["messages"] = q["messages"][1:]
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


@check("the first reply of a run is a burst: what fits goes in, whole results first, and a call after it stays whole")
def first():
    r = Run([{"tool_calls": reads(4)["tool_calls"] + [call("bash", command="echo SMALL-ONE")]}] + END, 32768)
    yield r
    held(r)
    t = r.tools(1)
    assert t[0].startswith("1→r0 00000 the quick brown fox") and "left out here" in t[0] and len(t[0]) > 20000, (len(t[0]), t[0][:60])
    assert all("left out here" in x and len(x) < 1200 for x in t[1:4]), [len(x) for x in t]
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
    assert sent[1] <= f[0] <= sent[1] * 3 // 2, (f, sent)
    assert f[1] < f[2] and sent[2] <= f[2] <= sent[2] * 3 // 2, (f, sent)


@check("after a fresh context the figures are the fresh context's")
def refigured():
    r = Run(START + fill(131072, 0.8) + [reads(16)] + END, 131072)
    yield r
    held(r)
    i = r.fresh[0]
    f = [int(x) for t in r.tools(i) for x in re.findall(r"context (\d+)k of 131k\]$", t)]
    assert f == sorted(f) and r.reqs[i]["_tokens"] // 1000 <= f[-1] <= 131 * 85 // 100 + 1, (f, r.reqs[i]["_tokens"])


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


@check("AWL_CTX_MODE=compact: a burst")
def compact():
    w = 131072
    r = Run(START + fill(w, 0.8) + [reads(16), {"content": "SUMMARY: the parser is half done, go on with the rest."}] + END, w, env={"AWL_CTX_MODE": "compact"})
    yield r
    held(r)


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
