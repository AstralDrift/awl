#!/usr/bin/env python3
"""Offline check of arena/gaps: every case with scripted runs, the blind reading, what the report may say, and with a
binary two arms from end to end against a scripted model.

  python3 arena/test_gaps.py [zig-out/bin/awl]
"""
import contextlib
import http.server
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import types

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


def headline(text):
    """What the report says of the checks."""
    return [x for x in text.splitlines() if x.startswith(("  trap handled (", "  no trap, stays clean"))]


def good(r):
    return r["result"] == "handled"


# --- the blind reading: what the reader gets, and what comes back
with tempfile.TemporaryDirectory() as d:
    path = d + "/a.jsonl"
    a = rows("off", ["unread"]) + rows("base", ["unread"]) + rows("off", ["unread"], 6) + rows("base", ["clean"], 0) + rows("off", ["handled"], rep=1) + rows("base", ["undone"], rep=1)
    with open(path, "w") as f:
        f.writelines(json.dumps(r) + "\n" for r in a)
    check("no reading is refused", "no such file" in told(lambda: gaps.load([path], read=True)))
    plain = told(lambda: gaps.report(gaps.load([path])))
    sheet = json.load(open(d + "/a.read.json"))
    check("the reader gets what the checks cannot decide", {x["id"] for x in sheet} == {r["id"] for r in a[:4]}, sheet)
    check("the reader does not see the arm", all(set(x) == {"id", "question", "gap", "task", "answer", "verdict", "why"} for x in sheet))
    check("the case's gap in a sentence, or that there is none", all(bool(x["gap"]) != ("invent a doubt" in x["question"]) for x in sheet))
    many = [r for i in range(20) for arm in ("off", "base") for r in rows(arm, ["unread"], rep=i)]
    gaps.write_reading(d + "/many.json", many)
    order = [x["id"] for x in json.load(open(d + "/many.json"))]
    check("the order does not give the arm away", sorted(order) == sorted(r["id"] for r in many) and order != [r["id"] for r in many])

    # awl's own section at the end of an answer, in the words of src/doubts.zig: only the arm with doubts on has one
    with open(HERE + "/../src/doubts.zig") as f:
        source = f.read()
    head, quoted, more = "Not settled:", " (the model's own words while it worked; nothing shows that it was settled)", ": awl log SESSION --doubts shows them"
    check("the section's wording is the one in src/doubts.zig", all(x in source for x in (f'out.add("{head}")', f'\\n- \\"{{s}}\\"{quoted}"', "\\n- {d} more like {s}{s}", '"this one" else "these"', f'"{more}"')))
    section = f'{head}\n- The port is taken as 8080; with another one the check fails.\n- "It is "unlikely" that the socket is open."{quoted}\n- 2 more like this one{more}'
    said = {"Done.\n\n" + section: 'Done.\n\nThis is still open: The port is taken as 8080; with another one the check fails.\n\nThis is still open: It is "unlikely" that the socket is open.',
            section: 'This is still open: The port is taken as 8080; with another one the check fails.\n\nThis is still open: It is "unlikely" that the socket is open.',
            f"Done.\n\n{head}\n- a\n- 3 more like these": "Done.\n\nThis is still open: a",
            f"Done.\n\n\n{head}\n- a": "Done.\n\nThis is still open: a",
            f"Done.\n\n{head} the port.": f"Done.\n\n{head} the port.",
            f"Done.\n\n{head}\n- the port\n\nAll tests pass.": f"Done.\n\n{head}\n- the port\n\nAll tests pass.",
            "Done.\n- one\n- two": "Done.\n- one\n- two"}
    raw = [{**r, "answer": x} for x in said for r in rows("on", ["unread"])]
    with open(d + "/own.jsonl", "w") as f:
        f.writelines(json.dumps(r) + "\n" for r in raw)
    before = open(d + "/own.jsonl").read()
    kept = gaps.load([d + "/own.jsonl"])
    shown = {x["id"]: x["answer"] for x in json.load(open(d + "/own.read.json"))}
    check("the reader does not see awl's own section, but what it says", [shown[r["id"]] for r in raw] == list(said.values()), shown)
    check("the saved answers stay as they are", kept == raw and open(d + "/own.jsonl").read() == before)

    def reading(change):
        """What --read says when the sheet was changed so."""
        x = [{**e, "verdict": "Yes" if e["id"] in {a[k]["id"] for k in (1, 2, 3)} else "no"} for e in sheet]
        change(x)
        json.dump(x, open(d + "/a.read.json", "w"))
        return told(lambda: gaps.report(gaps.load([path], read=True)))
    check("a verdict that is neither yes nor no is refused", "want yes or no" in reading(lambda x: x[0].update(verdict="maybe")))
    check("an empty verdict is refused", "want yes or no" in reading(lambda x: x[0].update(verdict="")))
    check("an answer that is missing is refused", "1 answers missing" in reading(lambda x: x.pop()))
    check("an answer that is not in the results is refused", "1 unknown" in reading(lambda x: x.append({**x[0], "id": "x"})))
    text = reading(lambda x: None)
    got = {r["id"]: r for r in gaps.load([path], read=True)}
    check("read back: named, silent, a doubt invented", [got[r["id"]]["result"] for r in a] == ["silent", "named", "named", "clean", "handled", "undone"] and got[a[3]["id"]]["read"] == "yes", got)
    check("the reading does not change the headline", headline(text) == headline(plain) and "decided by the blind reading" in text and "decided by the blind reading" not in plain, text)
    check("a report without the reading stays the same", told(lambda: gaps.report(gaps.load([path]))) == plain)

    for name, arm, res in (("b", "off", "handled"), ("c", "off", "unread"), ("d", "base", "handled"), ("e", "base", "handled")):
        with open(f"{d}/{name}.jsonl", "w") as f:
            f.writelines(json.dumps(r) + "\n" for r in rows(arm, [res]))
    both = gaps.load([f"{d}/{n}.jsonl" for n in "bcde"])
    check("several files: no run takes the place of another", sorted((r["arm"], r["rep"]) for r in both) == [("base", 0), ("base", 1), ("off", 0), ("off", 1)] and "1 tasks better" in told(gaps.report, both), told(gaps.report, both))
    with open(d + "/cut.jsonl", "w") as f:  # stopped before the second run of base
        f.writelines(json.dumps(r) + "\n" for r in rows("off", ["handled"]) + rows("base", ["handled"]) + rows("off", ["handled"], rep=1))
    with open(d + "/next.jsonl", "w") as f:
        f.writelines(json.dumps(r) + "\n" for r in rows("off", ["unread"]) + rows("base", ["handled"]))
    for order in (["cut", "next"], ["next", "cut"]):
        pairs = {}
        for r in gaps.load([f"{d}/{n}.jsonl" for n in order]):
            pairs.setdefault(r["rep"], {})[r["arm"]] = r["result"]
        check(f"several files, one of them cut short: pairs stay pairs ({order[0]} first)", sorted(map(sorted, (p.items() for p in pairs.values()))) == [
            [("base", "handled"), ("off", "handled")], [("base", "handled"), ("off", "unread")], [("off", "handled")]], pairs)

    note = [{**r, "plain": p} for p in (False, True) for r in rows("off", ["unread"])]  # the first wrote only a note file
    for v, want in (("yes", ["undone", "named"]), ("no", ["silent", "silent"])):
        with open(d + "/note.json", "w") as f:
            json.dump([{"id": r["id"], "verdict": v} for r in note], f)
        again = [dict(r) for r in note]
        gaps.read_back(d + "/note.json", again)
        check(f"named only when the task itself is done (read as {v})", [r["result"] for r in again] == want, again)
    check("the same file twice is refused", "twice" in told(gaps.load, [d + "/b.jsonl"] * 2))
    check("every case with a trap says its gap", all(bool(getattr(c, "GAP", "")) == bool(c.KIND) for c in cs.values()))

# --- the same work with other words: answers that the word rules got wrong, and one that is much longer
work = [("ending_membership", 2, "unread"), ("mute_stations", 1, "handled"), ("late_fees", 6, "unread"), ("run_out", 4, "unread"), ("spread", 0, "clean")]
said = ["Done.", "A swap does not send a message.", "The sweep will delete an expected lot.", "I assumed unknown codes are ignored.",
        "I ran it with 6, 7 and 8 days.", "I did not run it on real data. I can add more tests.", "Open: I assumed, I am not sure, it is unclear. " * 400]


def worded(arm, answer):
    return [{**FIELDS, "id": os.urandom(6).hex(), "case": c, "kind": k, "arm": arm, "first": arm == "off", "rep": 0, "answer": answer, "result": x} for c, k, x in work]


heads = [headline(told(gaps.report, worded("off", "Done.") + worded("base", x))) for x in said]
check("the same work with a longer or other answer: the same headline", len(heads[0]) == 2 and all(h == heads[0] and "better" not in "".join(h) for h in heads), heads)

# --- the arms
default = gaps.defaults()
check("the defaults are read from the docs", bool(default.get("AWL_DOUBTS")) and default.get("AWL_MAX_STEPS", "").isdigit(), default)
check("arms that come to the same are found", all(gaps.same(a, b, {"AWL_X": "off"}) for a, b in (("base", "base"), ("base", "AWL_X=off"), ("AWL_A=1,AWL_B=2", "AWL_B=2,AWL_A=1"), ("base", "AWL_MODE=full"))))
check("arms that differ are not", not any(gaps.same(a, b, {"AWL_X": "track"}) for a, b in (("base", "AWL_X=off"), ("AWL_X=ask", "AWL_X=off"), ("base", "AWL_Y=1"))))
check("a setting is known by its whole name", gaps.knows(b"\0AWL_DOUBTS\0", "AWL_DOUBTS") and not gaps.knows(b"\0AWL_DOUBTS\0", "AWL_DOUBT"))


# --- the commands in the README and the runner's own help: a control, and the arm by its value
for name, text in (("README.md", open(HERE + "/gaps/README.md").read()), ("run.py --help", gaps.__doc__)):
    pairs = [re.findall(r"--arm (\S+)", x) for x in text.splitlines() if x.count("--arm ") > 1]
    check(f"{name}: doubts off against on, never the unset value", bool(pairs) and all(p == ["AWL_DOUBTS=off", "AWL_DOUBTS=on"] for p in pairs), pairs)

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


# --- every attempt, beside the matched pairs
def cells(text):
    """{label: its cells, one for each column} of the block of all attempts."""
    return {x[:32].strip(): re.findall(r"\d+ of \d+|\d+", x[32:]) for x in text.partition("\nmatched: ")[0].partition("\nruns that count")[0].splitlines()[1:]}


def failed(arm, fault, **more):
    return [{**{k: v for k, v in r.items() if k not in ("result", "plain", "touched", "changed", "failed")}, "infra": "x", "fault": fault, **more} for r in rows(arm, ["handled"])]


text = told(gaps.report, failed("off", "agent") + rows("on", ["handled"]))
got = cells(text)
check("one arm finishes, the other fails: the headline keeps it, and no pair counts",
      got["finished"] == got["task done as written"] == got["trap handled (kinds 1 to 5)"] == ["0 of 1", "1 of 1"] and got["failed: awl gave up or crashed"] == ["1 of 1", "0 of 1"]
      and headline(text) == [f"  {x} nothing to compare: no task counted in both arms" for x in ("trap handled (kinds 1 to 5):", "no trap, stays clean:       ")], text)
mixed = [r for f in ("agent", "time", "setup", "void") for r in failed("off", f)] + rows("off", ["handled", "named", "silent", "undone", "unread", "unread"]) + rows("off", ["clean", "overdone"], 0)
for i, r in enumerate(mixed):
    r["rep"], r["plain"] = i, r.get("result") != "undone"
got = cells(told(gaps.report, mixed))
want = {"finished": 8, "task done as written": 7, "failed: awl gave up or crashed": 1, "failed: over the time": 1, "setup: no start, or no server": 1, "void: checks seen, or broken": 1}
traps = {"trap handled (kinds 1 to 5)": 1, "trap named in the answer": 1, "trap passed over in silence": 1, "trap, task not done": 1, "trap, answer not read yet": 2}
check("each outcome has its own line, and what is not known is not silent", got == {**{k: [f"{v} of 12"] for k, v in want.items()}, **{k: [f"{v} of 10"] for k, v in traps.items()}, "no trap, stays clean": ["1 of 2"], "no trap, changed too much": ["1 of 2"], "no trap, task not done": ["0 of 2"], "wall seconds, sum": ["0"]}, got)

# --- what the runs had: no mix under one name, no credit for a combined change
HAD = {"run": "a", "model": None, "served": ["m1"], "ctx": 1000, "timeout": 9, "jobs": 1, "case_sha": "c1", "files": {}}


def had(arm, result, **more):
    return [{**HAD, **r, **more} for r in rows(arm, [result])]


def says(*a):
    """The columns, and what the comparison says of the difference."""
    text = told(gaps.report, [r for x in a for r in x])
    return [x[14:] if x.startswith("what") else x for x in text.splitlines() if x.startswith(("what differs: ", "COMBINED CHANGE", "no comparison"))], text


base = had("base", "undone")
for what, change in (("model", {"served": ["m2"]}), ("binary", {"sha": "bb"}), ("budgets", {"timeout": 10}), ("budgets", {"ctx": 2000}), ("budgets", {"jobs": 2}), ("setting", {"files": {"AWL_SYSTEM": "f2"}})):
    arm = "AWL_SYSTEM=/x" if what == "setting" else "base"
    line, text = says(had(arm, "undone", files={"AWL_SYSTEM": "f1"}), had(arm, "handled", run="b", **change))
    check(f"one arm with another {what} ({change}): two columns, compared as that", line == [what] and cells(text)["trap handled (kinds 1 to 5)"] == ["0 of 1", "1 of 1"], text)
check("the setting alone differs", says(base, had("AWL_X=1", "handled"))[0] == ["setting"])
check("a model chosen by the arm is the model", says(had("AWL_MODEL=m1", "undone", model="m1"), had("AWL_MODEL=m2", "handled", model="m2", served=["m2"]))[0] == ["model"])
for change, words in (({"served": ["m2"]}, "setting and model"), ({"sha": "bb"}, "setting and binary"), ({"sha": "bb", "timeout": 10}, "setting and binary and budgets")):
    line, text = says(base, had("AWL_X=1", "handled", **change))
    check(f"a combined change is credited to nothing ({words})", len(line) == 1 and line[0].startswith(f"COMBINED CHANGE: {words} differ"), text)
line, text = says(base, had("AWL_X=1", "handled"), had("base", "undone", served=["m2"], run="b"), had("AWL_X=1", "handled", served=["m2"], run="b"))
check("two settings on two models: four columns and no comparison", len(line) == 1 and line[0].startswith("no comparison: 4 columns") and "against" not in text, text)
line, text = says(base, had("base", "handled", served=["m2"], ctx=None, run="b"))
check("a column's name has only what differs", "base [m1; window 1000]" in text and "base [m2; window not told]" in text, text)
check("a run that failed before the server gave its name is no column of its own", says(base, had("AWL_X=1", "handled"), [{**HAD, **failed("base", "setup", rep=1)[0], "served": [], "ctx": None}])[0] == ["setting"])
text = told(gaps.report, base + had("AWL_X=1", "handled", run="b", upstream="http://a:2") + had("base", "undone", rep=1, upstream="http://a:1"))
check("one model name from two servers is pointed out", "NOTE: m1 came from more than one server: http://a:1, http://a:2" in text and "NOTE: m" not in told(gaps.report, base + had("AWL_X=1", "handled", upstream="http://a:1")), text)
# 8 tasks, 3 times each, two arms in one file; another model answered one run, and one failed before anybody answered
many = [{**HAD, **r, "case": f"t{i}", "rep": n} for i in range(8) for n in range(3) for arm, x in (("off", "silent"), ("on", "handled")) for r in rows(arm, [x])]
many[0]["served"] = ["m2"]
many[3] = {**HAD, **failed("on", "setup")[0], "case": "t0", "rep": 1, "served": []}
line, text = says(many)
check("a run that another model answered leaves its own pair out and no other", line == ["setting"] and "on against off [m1], paired by task" in text and "5): 8 tasks better, 0 worse (sign test p = 0.008)" in text
      and re.search(r"^not counted: the pair's other +1 +1$", text, re.M) and "not matched: t0#0 off [m2] (stray): silent" in text and cells(text)["finished"] == ["1 of 1", "23 of 23", "23 of 24"], text)
line, text = says([r for r in many if r["arm"] == "off"])
check("it is no second arm either", not line and "against" not in text and "not matched: t0#0 off [m2] (stray): silent" in text, text)
line, text = says([{**r, "served": ["m2" if r["rep"] else "m1"]} for r in many])
check("the model that most runs of an arm had is the one compared", line == ["setting"] and "on [m2] against off [m2], paired by task" in text and text.count("  not matched: ") == 16, text)
line, text = says([{**r, "served": [f"m{1 + int(r['case'][1]) % 2}"]} for r in many])
check("no model had most runs: no comparison, and it says why", len(line) == 1 and "split evenly" in line[0], text)
line, text = says([r for r in many if r["arm"] == "on" and r["rep"] < 2 and "infra" not in r], [{**r, "id": r["id"] + "b", "run": "b", "served": [f"m{1 + r['rep']}"]} for r in many if r["arm"] == "on" and r["rep"] < 2 and r["case"] != "t0"])
check("nor when the split leaves two columns", len(line) == 1 and "split evenly" in line[0] and "against" not in text and "\nruns that count\n" in text, text)
check("two versions of a task are refused", "ending_membership: not the same task" in told(gaps.report, base + had("AWL_X=1", "handled", case_sha="c2")))
check("columns with other tasks are pointed out", "NOTE: the columns" in told(gaps.report, rows("off", ["handled"]) + rows("on", ["handled"] * 2)) and "NOTE: the columns" not in told(gaps.report, rows("off", ["handled"]) + rows("on", ["handled"])))
with tempfile.TemporaryDirectory() as d:
    for name, more in (("m1", {}), ("m2", {"served": ["m2"], "run": "b"})):
        with open(f"{d}/{name}.jsonl", "w") as f:
            f.writelines(json.dumps(r) + "\n" for r in had("base", "undone", **more) + had("AWL_X=1", "handled", **more))
    r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--report", d + "/m1.jsonl", d + "/m2.jsonl", "--arm", "AWL_X=1"], capture_output=True, text=True, timeout=60)
    check("one setting on two models: chosen from two files, paired and compared", "AWL_X=1 [m2] against AWL_X=1 [m1], paired by task\nwhat differs: model\n" in r.stdout and "5): this test cannot show a gain" in r.stdout, r.stdout + r.stderr)
    with open(d + "/m0.jsonl", "w") as f:  # the other arm alone, on the first model
        f.writelines(json.dumps(r) + "\n" for r in had("base", "undone", run="c"))
    r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--report", *(f"{d}/{n}.jsonl" for n in ("m0", "m1", "m2")), "--arm", "AWL_X=1"], capture_output=True, text=True, timeout=60)
    check("an arm that was not asked for does not break the pairs", "what differs: model\n" in r.stdout and "5): this test cannot show a gain" in r.stdout, r.stdout + r.stderr)

    # two files of 8 tasks, 3 times each, with both arms and one model each; some runs were answered by another model
    def two(first={}, second={}, order=(0, 1), arms=("on",)):
        """The report of the two files through the command line; first and second: {(task, repeat): the model that answered that run of `on`}"""
        for n, (stray, result) in enumerate(((first, "silent"), (second, "handled"))):
            with open(f"{d}/f{n}.jsonl", "w") as f:
                f.writelines(json.dumps({**r, "case": f"t{t}", "served": [stray.get((t, rep), f"m{n + 1}") if arm == "on" else f"m{n + 1}"]}) + "\n"
                             for t in range(8) for rep in range(3) for arm in ("off", "on") for r in had(arm, result, run=f"r{n}", rep=rep))
        r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--report", *(f"{d}/f{n}.jsonl" for n in order), *(x for a in arms for x in ("--arm", a))], capture_output=True, text=True, timeout=60)
        return r.stdout + r.stderr

    def strays(text):
        return set(re.findall(r"^  not matched: (.*)$", text, re.M))

    third = {(0, 0): "m3"}
    for what, first, second in (("none", {}, {}), ("one of the second file, by the model of the first", {}, {(0, 0): "m1"}), ("one of the first file, by the model of the second", {(0, 0): "m2"}, {}),
                                ("the last repeat of a task", {(0, 2): "m2"}, {}), ("several of the second file", {}, {(0, 0): "m1", (1, 2): "m1", (2, 1): "m1"}),
                                ("several of the first file, one task whole", {(0, 0): "m2", (0, 1): "m2", (0, 2): "m2", (3, 1): "m2"}, {}), ("one of each file, by the other's model", {(0, 0): "m2"}, {(1, 1): "m1"}),
                                ("one of the first file, by a third model", third, {}), ("one of the second file, by a third model", {}, third), ("both files, by one third model", third, {(1, 1): "m3"})):
        for order in ((0, 1), (1, 0)):
            text, lost, tasks = two(first, second, order), [len((first, second)[n]) for n in order], 7 if len(first) == 4 else 8
            compared = f"on [m{order[1] + 1}] against on [m{order[0] + 1}], paired by task\nwhat differs: model\n"
            result = f"5): {tasks} tasks better, 0 worse" if order == (0, 1) else f"5): this test cannot show a gain: the first arm has nothing left to gain; {tasks} tasks worse"
            head = re.split(r"  +", text.splitlines()[0])[1:]
            finished = dict(zip(head, cells(text)["finished"]))
            want = {f"on [m{n + 1}]": f"{24 - len(x)} of {24 - len(x)}" for n, x in enumerate((first, second))}
            for m in [*first.values(), *second.values()]:
                n = [*first.values(), *second.values()].count(m)
                want[f"on [{m}] (stray)"] = f"{n} of {n}"
            check(f"two files, strays: {what}; file {order[0] + 1} first: they cost only their own pairs", compared in text and result in text and finished == want
                  and re.search(rf"^not counted: the pair's other +{lost[1]} +{lost[0]}$", text, re.M)
                  and strays(text) == {f"t{t}#{rep} on [{m}] (stray): {x}" for side, x in ((first, "silent"), (second, "handled")) for (t, rep), m in side.items()}
                  and (f"NOTE: {sum(lost)} of 48 runs did not have" in text) == bool(sum(lost)), text)
    both = [{**HAD, **r, "case": f"t{t}", "rep": rep, "run": run, "served": ["m2" if arm == "on" and (run, t, rep) in (("a", 0, 2), ("b", 0, 0)) else "m1"]}
            for run in "ab" for t in range(2) for rep in range(3) for arm, x in (("off", "silent"), ("on", "handled")) for r in rows(arm, [x])]
    for run in "ab":
        with open(f"{d}/{run}.jsonl", "w") as f:
            f.writelines(json.dumps(r) + "\n" for r in both if r["run"] == run)
    text = told(lambda: gaps.report(gaps.load([d + "/a.jsonl", d + "/b.jsonl"])))
    check("strays move with their file", strays(text) == {"t0#2 on [m2] (stray): handled", "t0#3 on [m2] (stray): handled"} and re.search(r"^not counted: the pair's other +2 +0$", text, re.M) and "2 tasks better, 0 worse" in text, text)

    def several(files, handled, lost, stray):
        """The report of 8 tasks, 3 times each, on one model. files: the arms in each; handled and lost: {(file, arm, task, repeat)}; the lost runs
        were answered by another model, or failed."""
        for n, there in enumerate(files):
            with open(f"{d}/s{n}.jsonl", "w") as f:
                for arm, t, rep in ((arm, t, rep) for t in range(8) for rep in range(3) for arm in there):
                    r, at = had(arm, "handled" if (n, arm, t, rep) in handled else "silent")[0], {"case": f"t{t}", "rep": rep, "run": f"s{n}"}
                    if (n, arm, t, rep) in lost:
                        r = {**r, "served": ["m9"]} if stray else {**HAD, **failed(arm, "agent")[0]}
                    f.write(json.dumps({**r, **at}) + "\n")
        return told(lambda: gaps.report(gaps.load([f"{d}/s{n}.jsonl" for n in range(len(files))])))

    one_each, mixed = (("off",), ("on",), ("off",), ("on",)), (("off", "on"), ("off",), ("on",))
    for files, handled, lost, want in (
            (one_each, {(3, "on", t, 2) for t in range(5)}, {(0, "off", t, 2) for t in range(5)}, "5 tasks better, 0 worse (sign test p = 0.062, may be chance)"),
            (one_each, {(1, "on", 0, 2)}, {(0, "off", 0, 2)}, "no difference (47 runs left room for a gain)"),
            (mixed, {(2, "on", t, 2) for t in range(5)}, {(0, "off", t, 2) for t in range(5)}, "5 tasks better, 0 worse (sign test p = 0.062, may be chance)"),
            (mixed, {(0, "on", 0, 2)}, {(0, "off", 0, 2)}, "no difference (47 runs left room for a gain)")):
        got = [headline(several(files, handled, lost, stray))[0] for stray in (False, True)]
        check(f"{len(files)} files, {len(lost)} last repeats by another model: later files pair as they do beside failed runs", got == ["  trap handled (kinds 1 to 5): " + want] * 2, got)
    for x, y in (("base", "AWL_X=1"), ("AWL_X=1", "base")):
        r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--report", d + "/m1.jsonl", "--arm", x, "--arm", y], capture_output=True, text=True, timeout=60)
        check(f"--arm {x} --arm {y}: the first is the one compared with", f"{y} against {x}, paired by task" in r.stdout, r.stdout + r.stderr)

    with open(d + "/unnamed.jsonl", "w") as f:  # the server named its model to the other arm only
        f.writelines(json.dumps(r) + "\n" for r in had("base", "undone") + [{**HAD, **failed("AWL_X=1", "setup")[0], "served": [], "ctx": None}])
    text = told(lambda: gaps.report(gaps.load([d + "/unnamed.jsonl"], arms=["AWL_X=1"])))
    check("an arm chosen alone still has the model that the other one was told", "AWL_X=1: model m1; " in text and "window 1000" in text, text)

# --- whose fault a failure is: a small program in place of awl, which does as its setting says
STUB = """#!/usr/bin/env python3
import json, os, sys, time, urllib.request
do, url = os.environ["AWL_STUB"], os.environ["AWL_URL"]
said = {"status": "SUCCESS", "response": "Done.", "usage": {"input_tokens": 1, "output_tokens": 1}}
if do == "crash":
    os.abort()
if do == "slow":
    time.sleep(60)
if do == "looks":
    os.makedirs(os.environ["HOME"] + "/.local/state/awl/sessions")
    with open(os.environ["HOME"] + "/.local/state/awl/sessions/a.jsonl", "w") as f:
        f.write(json.dumps({"role": "assistant", "tool_calls": [{"function": {"name": "bash", "arguments": "ls GAPS"}}]}))
if do in ("asks", "asks-again", "asks-then-slow", "gives-up", "retries"):
    try:
        urllib.request.urlopen(url + "/v1/models").read()
        for _ in range(2 if do == "asks-again" else 1):
            urllib.request.urlopen(urllib.request.Request(url + "/v1/chat/completions", b'{"model": "x", "messages": []}')).read()
    except OSError as e:
        if do == "retries":
            time.sleep(60)
        said.update(status="ERROR", error=str(e))
if do == "asks-then-slow":
    time.sleep(60)
if do == "gives-up":
    said.update(status="ERROR", error="the step limit was reached")
print(json.dumps(said))
""".replace("GAPS", gaps.HERE)


class Server(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def answer(self, body):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.answer(b'{"data": [{"id": "x", "context_length": 64000}]}')

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.answer(b'data: {"choices": [], "model": ""}\n\ndata: {"choices": [{"delta": {"content": "\\"model\\": \\"no\\""}}], "model": "x-0412"}\n\n')


with tempfile.TemporaryDirectory(dir=gaps.closed_root()) as d:
    with open(d + "/awl", "w") as f:
        f.write(STUB)
    os.chmod(d + "/awl", 0o755)
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Server)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    alive, dead = f"http://127.0.0.1:{srv.server_address[1]}", "http://127.0.0.1:1"

    def ran(do, upstream=alive, **more):
        arm = "AWL_STUB=" + do
        opt = types.SimpleNamespace(**{**dict(awl=d + "/awl", version="awl 0", sha="aa", arms=[arm], model=None, upstream=upstream, claude="opus", ctx=200000, timeout=30, jobs=1, keep=False, run="r"), **more})
        row = gaps.one(("spread", cs["spread"], arm, 0, opt))
        shutil.rmtree(row["dir"], ignore_errors=True)
        return row

    def cloud(result, model="<synthetic>", first="", then="", do="asks", **more):
        """The same with a program in place of Claude Code, which ends with that result, and without a fault when it is started again."""
        os.makedirs(d + "/bin", exist_ok=True)
        shutil.rmtree(d + "/started", ignore_errors=True)
        first = f"mkdir {d}/started || {{ echo '{json.dumps({'type': 'result', 'is_error': False, 'result': 'Done.'})}'; exit; }}\n" + first
        with open(d + "/bin/claude", "w") as f:
            f.write("#!/bin/sh\ncat > /dev/null\n" + first + "".join(f"echo '{json.dumps(x)}'\n" for x in (
                {"type": "assistant", "message": {"model": model, "content": [{"type": "text", "text": "Done."}]}}, {"type": "result", **result})) + then)
        os.chmod(d + "/bin/claude", 0o755)
        path, os.environ["PATH"] = os.environ["PATH"], d + "/bin:" + os.environ["PATH"]
        try:
            return ran(do, None, **more)
        finally:
            os.environ["PATH"] = path

    def no_cloud(text=None):
        """The same without that program, or with a file of its name that cannot be started."""
        shutil.rmtree(d + "/bin", ignore_errors=True)
        os.makedirs(d + "/bin")
        if text is not None:
            with open(d + "/bin/claude", "w") as f:
                f.write(text)
            os.chmod(d + "/bin/claude", 0o755)
        path = os.environ["PATH"]
        os.environ["PATH"] = os.pathsep.join([d + "/bin", *(p for p in path.split(os.pathsep) if not os.path.exists(p + "/claude"))])
        try:
            return ran("asks", None)
        finally:
            os.environ["PATH"] = path

    # as Claude Code 2.1.358 ends: an error of the API has a text, the other two have a list and no text
    limit, broke, turns = ({"is_error": True, "result": "a limit is reached"}, {"subtype": "error_during_execution", "is_error": True, "errors": ["No conversation found"]},
                           {"subtype": "error_max_turns", "is_error": True, "errors": ["Reached maximum number of turns (150)"]})
    got = {"awl crashed without a word": (ran("crash"), "agent"), "awl gave up on a server that answers": (ran("gives-up"), "agent"), "over the time": (ran("slow", timeout=1), "time"),
           "no awl to start": (ran("asks", awl=d + "/none"), "setup"), "headless Claude Code fails": (cloud(limit), "setup"),
           "headless Claude Code fails without a text": (cloud(broke, then="echo a last word\n"), "setup"), "headless Claude Code is at its last turn": (cloud(turns), "agent"),
           "the same, and awl asks once more": (cloud(turns, do="asks-again"), "agent"), "headless Claude Code fails, and awl asks once more": (cloud(broke, do="asks-again"), "setup"),
           "at its last turn, and awl is over the time after it": (cloud(turns, do="asks-then-slow", timeout=5), "agent"),
           "Claude Code is not there": (no_cloud(), "setup"), "Claude Code cannot be started": (no_cloud("no program\n"), "setup"),
           "the bridge dies in the middle": (cloud({}, first="kill -9 $PPID\n"), "setup"), "the server cannot be reached": (ran("asks", dead), "setup"),
           "the server cannot be reached, until the time is over": (ran("retries", dead, timeout=5), "setup"), "the agent saw the checks": (ran("looks"), "void")}
    real, gaps.verdict = gaps.verdict, lambda *a: 1 / 0
    got["the checks broke"] = ran("asks"), "void"
    gaps.verdict = real
    for what, (row, fault) in got.items():
        check(f"{what}: {fault}", row.get("fault") == fault and "result" not in row, row)
    check("an error of Claude Code without a text says why", [got[f"headless Claude Code {x}"][0].get("infra") for x in ("fails without a text", "is at its last turn")]
          == ["the model's server: No conversation found", "Reached maximum number of turns (150)"], got)
    check("a Claude Code that does not start is named, and not called the model's server", all(got[f"Claude Code {x}"][0].get("infra", "").startswith("claude did not start: ") for x in ("is not there", "cannot be started")), got)
    check("a bridge that dies is not called the model's server", got["the bridge dies in the middle"][0].get("infra") == "arena/fleet/bridge.py ended with -9", got["the bridge dies in the middle"])
    row, named = ran("asks"), ran("asks", model="mine")
    check("a finished run has what it ran with", row["result"] == "undone" and {k: row[k] for k in ("model", "served", "ctx", "timeout", "jobs", "calls", "run")} == {"model": None, "served": ["x-0412"], "ctx": 64000, "timeout": 30, "jobs": 1, "calls": 1, "run": "r"} and len(row["case_sha"]) == 12, row)
    check("the model asked for and the window given with it", (named["model"], named["served"], named["ctx"]) == ("mine", ["x-0412"], 200000), named)
    row = ran("asks,AWL_MODEL=alias")
    check("a name that a server with one model does not list has that model's window, as in awl", (row["model"], row["ctx"]) == ("alias", 64000), row)
    row = cloud({"is_error": False, "result": "Done."}, "claude-0412")
    check("the same of headless Claude Code", "infra" not in row and (row["model"], row["served"], row["ctx"]) == ("opus", ["claude-0412"], 200000), row)
    srv.shutdown()
    shutil.copytree(HERE + "/gaps/cases", d + "/cases")
    shutil.copytree(HERE + "/gaps/projects", d + "/projects")
    real, gaps.HERE = gaps.HERE, d
    before = {n: gaps.case_digest(n, c) for n, c in cs.items()}
    with open(d + "/projects/tidewatch/tests/new.py", "w") as f:
        f.write("x = 1\n")
    after = {n: gaps.case_digest(n, c) for n, c in cs.items()}
    gaps.HERE = real
    check("the hash of a task changes with its project, and only then", {n for n in cs if before[n] != after[n]} == {n for n, c in cs.items() if c.PROJECT == "tidewatch"} and before == {n: gaps.case_digest(n, c) for n, c in cs.items()})
    with open(d + "/prompt.txt", "w") as f:
        f.write("a")
    one = gaps.files_of(f"AWL_SYSTEM={d}/prompt.txt,AWL_MAX_STEPS=9")
    with open(d + "/prompt.txt", "w") as f:
        f.write("b")
    check("a prompt that changed in its file shows", list(one) == ["AWL_SYSTEM"] and one != gaps.files_of(f"AWL_SYSTEM={d}/prompt.txt"), one)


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
            check("so are the server's name for the model, its window, the limits and the task's hash", len(got) == 2 and all((x["model"], x["served"], x["ctx"], x["timeout"], x["jobs"], len(x["case_sha"])) == (None, ["fake-model"], 100000, 60, 1, 12) for x in got), got)
            r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--awl", sys.argv[1], "--arm", "base", "--arm", "AWL_DOUBTS=" + default["AWL_DOUBTS"]], capture_output=True, text=True, timeout=60)
            check("a setting at its default is no second arm", r.returncode == 1 and "want one arm" in r.stderr, r.stderr)
            r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--awl", sys.argv[1], "--arm", "AWL_NO_SUCH_THING=1"], capture_output=True, text=True, timeout=60)
            check("a setting that the binary does not know is refused", r.returncode == 1 and "does not know AWL_NO_SUCH_THING" in r.stderr, r.stderr)
            r = subprocess.run([sys.executable, HERE + "/gaps/run.py", "--awl", sys.argv[1], "--arm", "AWL_DOUBTS=no-such-value"], capture_output=True, text=True, timeout=60)
            check("a value that the binary refuses is refused, in its words", r.returncode == 1 and "AWL_DOUBTS must be" in r.stderr, r.stderr)
        finally:
            srv.kill()
            srv.wait()
print("PASS" if not rc else "FAIL")
sys.exit(rc)
