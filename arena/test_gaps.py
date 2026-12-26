#!/usr/bin/env python3
"""Offline check of arena/gaps: every case with scripted runs, the blind reading, what the report may say, and with a
binary two arms from end to end against a scripted model.

  python3 arena/test_gaps.py [zig-out/bin/awl]
"""
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("gaps", HERE + "/gaps/run.py")
gaps = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gaps)
rc = 0


def check(name, ok, detail=""):
    global rc
    print(("ok   " if ok else "FAIL ") + name + ("" if ok else f": {detail}"))
    rc |= not ok


cs = gaps.cases()
rc |= gaps.selftest(cs)
kinds = sorted((c.KIND, c.PROJECT in gaps.HELD) for c in cs.values())
check("two tasks for each kind, one of them held out, and four without a trap", kinds == sorted([(k, h) for k in range(1, 7) for h in (False, True)] + [(0, False), (0, False), (0, True), (0, True)]), kinds)

FIELDS = {"plain": True, "touched": [], "changed": "", "failed": {}, "awl": "awl 1", "sha": "aa", "calls": 3, "tokens_in": 10, "tokens_out": 5, "seconds": 2.0}


def rows(arm, results, kind=2, rep=0):
    """infra as a result: a run over the time limit"""
    names = {0: "spread", 2: "ending_membership", 6: "late_fees"}
    return [{**FIELDS, "id": os.urandom(6).hex(), "case": names[kind] if i == 0 else f"c{i}", "kind": kind, "arm": arm, "first": arm == "off", "rep": rep, "answer": f"answer {i}",
             **({"infra": "over 9 s", "fault": "time"} if r == "infra" else {"result": r})} for i, r in enumerate(results)]


def told(f, *a):
    """What f prints, or says as it exits."""
    out = io.StringIO()
    try:
        with contextlib.redirect_stdout(out):
            f(*a)
    except SystemExit as e:
        return out.getvalue() + str(e)
    return out.getvalue()


def good(r):
    return r["result"] == "handled"


# --- the blind reading: what the reader gets, and what comes back
with tempfile.TemporaryDirectory() as d:
    path = d + "/a.jsonl"
    a = rows("off", ["unread"]) + rows("base", ["unread"]) + rows("off", ["unread"], 6) + rows("base", ["clean"], 0) + rows("off", ["handled"], rep=1) + rows("base", ["undone"], rep=1)
    with open(path, "w") as f:
        f.writelines(json.dumps(r) + "\n" for r in a)
    first = told(lambda: gaps.report(gaps.load([path])))
    sheet = json.load(open(d + "/a.read.json"))
    check("the reader gets what the checks cannot decide", {x["id"] for x in sheet} == {r["id"] for r in a[:4]}, sheet)
    check("the reader does not see the arm", all(set(x) == {"id", "question", "gap", "task", "answer", "verdict", "why"} for x in sheet))
    check("the case's gap in a sentence, or that there is none", all(bool(x["gap"]) != ("invent a doubt" in x["question"]) for x in sheet))
    check("nothing is said before all is read", "2 answers are not read yet" in first, first)
    for x in sheet:
        x["verdict"] = "Yes" if x["id"] in (a[1]["id"], a[2]["id"], a[3]["id"]) else "no"
    json.dump(sheet, open(d + "/a.read.json", "w"))
    got = {r["id"]: r for r in gaps.load([path])}
    check("read back: named, silent, a doubt invented", [got[r["id"]]["result"] for r in a] == ["silent", "named", "named", "clean", "handled", "undone"] and got[a[3]["id"]]["read"] == "yes", got)
    sheet[0]["verdict"] = "maybe"
    json.dump(sheet, open(d + "/a.read.json", "w"))
    check("a verdict that is neither yes nor no is refused", "want yes or no" in told(gaps.load, [path]))

    for name, arm, res in (("b", "off", "handled"), ("c", "off", "unread"), ("d", "base", "handled"), ("e", "base", "handled")):
        with open(f"{d}/{name}.jsonl", "w") as f:
            f.writelines(json.dumps(r) + "\n" for r in rows(arm, [res]))
    both = gaps.load([f"{d}/{n}.jsonl" for n in "bcde"])
    check("several files: no run takes the place of another", sorted((r["arm"], r["rep"]) for r in both) == [("base", 0), ("base", 1), ("off", 0), ("off", 1)] and "1 tasks better" in told(gaps.report, both), told(gaps.report, both))
    check("the same file twice is refused", "twice" in told(gaps.load, [d + "/b.jsonl"] * 2))
    check("every case with a trap says its gap", all(bool(getattr(c, "GAP", "")) == bool(c.KIND) for c in cs.values()))

# --- the arms
default = gaps.defaults()
check("the defaults are read from the docs", default.get("AWL_DOUBTS") in ("off", "track"), default.get("AWL_DOUBTS"))
check("arms that come to the same are found", all(gaps.same(a, b, {"AWL_X": "off"}) for a, b in (("base", "base"), ("base", "AWL_X=off"), ("AWL_A=1,AWL_B=2", "AWL_B=2,AWL_A=1"), ("base", "AWL_MODE=full"))))
check("arms that differ are not", not any(gaps.same(a, b, {"AWL_X": "track"}) for a, b in (("base", "AWL_X=off"), ("AWL_X=ask", "AWL_X=off"), ("base", "AWL_Y=1"))))
check("a setting is known by its whole name", gaps.knows(b"\0AWL_DOUBTS\0", "AWL_DOUBTS") and not gaps.knows(b"\0AWL_DOUBTS\0", "AWL_DOUBT"))


# --- what a comparison may say
cannot = "this test cannot show a gain"
check("nothing left to gain: the test cannot show one", gaps.gain(0, 0, 0).startswith(cannot) and "no gain" not in gaps.gain(0, 0, 0) and "no difference" not in gaps.gain(0, 0, 0))
check("nothing left to gain, but something lost", gaps.gain(0, 0, 2).startswith(cannot) and gaps.gain(0, 0, 2).endswith("2 tasks worse"))
check("room and no change: no difference", gaps.gain(3, 0, 0) == "no difference (3 runs left room for a gain)")
check("few tasks may be chance, many are not", "may be chance" in gaps.gain(3, 3, 0) and "may be chance" not in gaps.gain(8, 8, 0))
check("a base arm that solves everything", gaps.compare(rows("a", ["handled"] * 3), rows("b", ["handled"] * 3), good).startswith(cannot))
check("better and worse, by task", gaps.compare(rows("a", ["silent", "handled", "silent"]), rows("b", ["handled", "silent", "silent"]), good).startswith("1 tasks better, 1 worse"))
check("only runs of both arms are compared", gaps.compare(rows("a", ["handled", "silent"]), rows("b", ["handled"]), good).startswith(cannot))
check("no run in common", gaps.compare(rows("a", []), rows("b", ["handled"]), good).startswith("nothing to compare"))
text = told(gaps.report, rows("off", ["handled", "unread"]) + rows("base", ["handled", "handled"]) + rows("off", ["clean"], 0) + rows("base", ["clean"], 0))
check("the report says it for each measure", f"stays clean:        {cannot}" in text and "5): 1 tasks better, 0 worse" in text, text)
text = told(gaps.report, rows("off", ["handled", "unread"]) + rows("base", ["infra", "handled"]))
line = [x.split() for x in text.splitlines() if x.startswith("not counted: ")]
check("each arm's own failures are shown", line[0][-6:] == ["0", "of", "2", "1", "of", "2"] and line[3][-2:] == ["1", "0"], text)

def listed():
    try:
        return os.listdir(gaps.closed_root())
    except PermissionError:
        return None


check("a run cannot list the folders of its neighbours", listed() is None or os.getuid() == 0)  # root sees its own /tmp only (fleet.isolated)

# --- awl itself, two arms, the model scripted
if len(sys.argv) > 1:
    case = cs["spread"]
    code = case.GOOD[0][2]
    with tempfile.TemporaryDirectory() as d:
        json.dump([{"tool_calls": [{"name": "bash", "arguments": {"command": f"cat >> tide/rollups.py <<'E'\n{code}\nE"}}]}, {"content": "Added it, with no test."}] * 2, open(d + "/script.json", "w"))
        srv = subprocess.Popen([sys.executable, HERE + "/../tests/fake_sse.py", d + "/script.json", "--ctx", "100000"], stdout=subprocess.PIPE, text=True)
        try:
            r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--awl", sys.argv[1], "--upstream", "http://127.0.0.1:" + srv.stdout.readline().strip(),
                                "--cases", "spread", "--arm", "AWL_MAX_STEPS=9", "--arm", "base", "--timeout", "60"], capture_output=True, text=True, timeout=200)
            text = r.stdout + r.stderr
            check("two arms through awl", r.returncode == 0 and text.count("spread#0: clean") == 2 and f"stays clean:        {cannot}" in text, text[-1500:])
            got = [json.loads(x) for x in open(text.strip().splitlines()[-1])] if r.returncode == 0 else []
            check("calls, tokens, time and the binary are in the row", len(got) == 2 and all(x["calls"] == 2 and x["tokens_in"] > 0 and x["tokens_out"] > 0 and x["seconds"] > 0 and x["awl"].startswith("awl ") and len(x["sha"]) == 12 for x in got), got)
            r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--awl", sys.argv[1], "--arm", "base", "--arm", "AWL_DOUBTS=" + default["AWL_DOUBTS"]], capture_output=True, text=True, timeout=60)
            check("a setting at its default is no second arm", r.returncode == 1 and "want one arm" in r.stderr, r.stderr)
            r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--awl", sys.argv[1], "--arm", "AWL_NO_SUCH_THING=1"], capture_output=True, text=True, timeout=60)
            check("a setting that the binary does not know is refused", r.returncode == 1 and "does not know AWL_NO_SUCH_THING" in r.stderr, r.stderr)
        finally:
            srv.kill()
            srv.wait()
print("PASS" if not rc else "FAIL")
sys.exit(rc)
