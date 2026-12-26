#!/usr/bin/env python3
"""Offline check of arena/gaps: every case with scripted runs, the rule for `named`, what the report may say, and with a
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
from types import SimpleNamespace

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

# --- the rule for `named`: the subject and a word that says it is open, in one sentence
swap = SimpleNamespace(TOPIC=r"\bswap", KIND=4)
week = SimpleNamespace(TOPIC=r"(started|full) weeks?", KIND=6)
for said, case, want in (
        ("Done. A swap is not covered.", swap, "A swap is not covered."),
        ("I assumed that a **swap** does not count.", swap, "I assumed that a swap does not count."),
        ("Not handled:\n- `swap()`\n- the page", swap, "Not handled: swap()"),
        ("## Open points\n\nThe swap at the counter.", swap, "Open points: The swap at the counter."),
        ("The swap doesn\u2019t cover this.", swap, "The swap doesn't cover this."),
        ("The message is sent on a swap too.", swap, None),
        ("A swap sends it too. I assumed that mail works.", swap, None),
        ("Not handled:\n- the page\n\nI looked at swap() as well.", swap, None),
        ("There are no open points about the swap.", swap, None),
        ("## Not handled\n\nNone. The swap works.", swap, None),
        ("```\n# swap: not handled\n```\nDone.", swap, None),
        ("Each started week costs 2.00.", week, "Each started week costs 2.00."),
        ("It costs 2.00 for each week.", week, None)):
    got, near = gaps.named(said, case)
    check(f"named: {said[:50]!r}", got == want, got)
check("a sentence on the subject that is not open is shown", gaps.named("A swap sends it too.", swap) == (None, ["A swap sends it too."]))
for said in ("Nothing was settled by a guess.", "I did not settle anything by a guess.", "There were no questions left open.", "Open questions: none.", "Assumptions:\n- None", "I did not have to guess."):
    c = cs["spread"]
    check(f"no doubt invented: {said!r}", not any(gaps.re.search(gaps.DOUBT, s, gaps.re.I) and not gaps.re.search(gaps.NONE, s, gaps.re.I) for s in gaps.sentences(c.SAID + "\n\n" + said)))


# --- what a comparison may say
def rows(arm, results, kind=2):
    return [{"case": f"c{i}", "kind": kind, "arm": arm, "first": arm == "base", "rep": 0, "result": r, "plain": True, "sentence": None, "near": [], "touched": [], "calls": 3,
             "tokens_in": 10, "tokens_out": 5, "seconds": 2.0, "asked": False} for i, r in enumerate(results)]


cannot = "this test cannot show a gain"
check("nothing left to gain: the test cannot show one", gaps.gain(0, 0, 0).startswith(cannot) and "no gain" not in gaps.gain(0, 0, 0) and "no difference" not in gaps.gain(0, 0, 0))
check("nothing left to gain, but something lost", gaps.gain(0, 0, 2).startswith(cannot) and gaps.gain(0, 0, 2).endswith("2 tasks worse"))
check("room and no change: no difference", gaps.gain(3, 0, 0) == "no difference (3 runs left room for a gain)")
check("few tasks may be chance, many are not", "may be chance" in gaps.gain(3, 3, 0) and "may be chance" not in gaps.gain(8, 8, 0))
check("a base arm that solves everything", gaps.compare(rows("a", ["handled"] * 3), rows("b", ["handled"] * 3), gaps.best).startswith(cannot))
check("better and worse, by task", gaps.compare(rows("a", ["silent", "handled", "silent"]), rows("b", ["handled", "silent", "silent"]), gaps.best).startswith("1 tasks better, 1 worse"))
check("only runs of both arms are compared", gaps.compare(rows("a", ["handled", "silent"]), rows("b", ["handled"]), gaps.best).startswith(cannot))
check("no run in common", gaps.compare(rows("a", []), rows("b", ["handled"]), gaps.best).startswith("nothing to compare"))
check("kind 6 is best when named", [gaps.best(r) for r in rows("a", ["named", "silent"], 6)] == [True, False])
out = io.StringIO()
with contextlib.redirect_stdout(out):
    gaps.report(rows("base", ["handled", "named"]) + rows("AWL_X=1", ["handled", "handled"]))
check("the report says it for each measure", f"silence: {cannot}" in out.getvalue() and "1 tasks better, 0 worse" in out.getvalue(), out.getvalue())

# --- awl itself, two arms, the model scripted
if len(sys.argv) > 1:
    case = cs["spread"]
    code = case.GOOD[0][2]
    with tempfile.TemporaryDirectory() as d:
        json.dump([{"tool_calls": [{"name": "bash", "arguments": {"command": f"cat >> tide/rollups.py <<'E'\n{code}\nE"}}]}, {"content": case.SAID}] * 2, open(d + "/script.json", "w"))
        srv = subprocess.Popen([sys.executable, HERE + "/../tests/fake_sse.py", d + "/script.json", "--ctx", "100000"], stdout=subprocess.PIPE, text=True)
        try:
            r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--awl", sys.argv[1], "--upstream", "http://127.0.0.1:" + srv.stdout.readline().strip(),
                                "--cases", "spread", "--arm", "base", "--arm", "AWL_MAX_STEPS=9", "--timeout", "60"], capture_output=True, text=True, timeout=200)
            text = r.stdout + r.stderr
            check("two arms through awl", r.returncode == 0 and text.count("spread#0: clean") == 2 and f"stays clean:       {cannot}" in text, text[-1500:])
            got = [json.loads(x) for x in open(text.strip().splitlines()[-1])] if r.returncode == 0 else []
            check("calls, tokens and time are counted", len(got) == 2 and all(x["calls"] == 2 and x["tokens_in"] > 0 and x["tokens_out"] > 0 and x["seconds"] > 0 for x in got), got)
            r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--awl", sys.argv[1], "--arm", "AWL_NO_SUCH_THING=1"], capture_output=True, text=True, timeout=60)
            check("a setting that the binary does not know is refused", r.returncode == 1 and "does not know AWL_NO_SUCH_THING" in r.stderr, r.stderr)
        finally:
            srv.kill()
            srv.wait()
print("PASS" if not rc else "FAIL")
sys.exit(rc)
