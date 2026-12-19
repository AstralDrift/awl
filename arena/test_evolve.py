#!/usr/bin/env python3
"""Offline checks for arena/evolve.py's decision rule, settings, and lesson verdicts: python3 arena/test_evolve.py"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import evolve  # noqa: E402

fails = 0


def check(name, cond):
    global fails
    print(("ok   " if cond else "FAIL ") + name)
    fails += not cond


def row(task, ok, wall, prompt, out):
    return {"task": task, "success": ok, "wall_s": wall, "turns": 3, "prompt_tokens": prompt, "completion_tokens": out}


best = evolve.score([row("a", True, 100, 9000, 1000), row("b", False, 50, 4000, 500)])
check("score counts every run's tokens, a failed one too", best["tokens"] == 14500 and best["pass"] == 1)
fewer = evolve.score([row("a", True, 100, 8000, 900), row("b", False, 50, 3600, 400)])  # 12900: 11% fewer, same time
slower_fewer = evolve.score([row("a", True, 140, 8000, 900), row("b", False, 50, 3600, 400)])
check("tokens: 11% fewer at the same passes is better", evolve.better(fewer, best, "tokens"))
check("wall: the same time is not better (the default rule is unchanged)", not evolve.better(fewer, best))
check("tokens: wall time does not count", evolve.better(slower_fewer, best, "tokens"))
near = evolve.score([row("a", True, 100, 8800, 1000), row("b", False, 50, 4000, 500)])  # 1.4% fewer
check("tokens: under 5% fewer is not better", not evolve.better(near, best, "tokens"))
lost = evolve.score([row("a", False, 10, 100, 10), row("b", False, 10, 100, 10)])
check("tokens: a lost task is never bought with tokens", not evolve.better(lost, best, "tokens"))
won = evolve.score([row("a", True, 100, 20000, 1000), row("b", True, 50, 9000, 500)])
check("one more pass wins whatever it costs", evolve.better(won, best, "tokens"))
p = evolve.pooled(fewer, best)
check("pooled sums tokens", p["tokens"] == 27400 and p["n"] == 4)
check("cost line names the objective", evolve.cost(best, "tokens") == "14500 tokens" and evolve.cost(best, "wall") == "150 s")
zero = evolve.score([row("a", False, 5, 0, 0), row("b", False, 5, 0, 0)])
check("tokens: a base with no tokens recorded is never beaten on tokens", not evolve.better(zero, zero, "tokens"))
short = evolve.score([row("a", True, 100, 9000, 1000)])
nothing = evolve.score([row("a", True, 100, 0, 0), row("b", False, 50, 0, 0)])
check("tokens: a candidate with no tokens recorded never wins on tokens", not evolve.better(nothing, best, "tokens"))
other = evolve.score([row("a", True, 100, 8000, 900), row("c", False, 50, 3600, 400)])
check("an arm that ran other tasks never wins", not evolve.better(other, best, "tokens"))
check("an arm that ran fewer tasks never wins", not evolve.better(short, best, "tokens") and not evolve.better(short, best))
check("env pairs take AWL_ settings", evolve.env_pairs(["AWL_PLAN=on", "AWL_THINKING=off"]) == {"AWL_PLAN": "on", "AWL_THINKING": "off"})

here = os.path.dirname(os.path.abspath(__file__))
d = tempfile.mkdtemp()
try:
    check("a state from before setup.json: wall, no env", evolve.setup(d) == {"objective": "wall", "env": {}})
    bads = (["--env", "PATH=/x"], ["--env", "AWL_SYSTEM=f"], ["--env", "AWL_URL=http://x"], ["--env", "AWL_THINKING"],
            ["--env", "AWL_THINKING=off", "--env", "AWL_THINKING=on"], ["--env"], ["--objective", "speed"], ["--objective"], ["--timeout"], ["--timeout", "abc"])
    for bad in bads:
        r = subprocess.run([sys.executable, os.path.join(here, "evolve.py"), "init", "zz-never-made", *bad], capture_output=True, text=True)
        check(f"refused before any state is made: {' '.join(bad)}", r.returncode != 0 and "Traceback" not in r.stderr
              and not os.path.exists(os.path.join(here, "evolve", "zz-never-made")))
    json.dump({"objective": "tokens", "env": {"AWL_PLAN": "on"}}, open(os.path.join(d, "setup.json"), "w"))
    check("setup.json is read back", evolve.objective(d) == "tokens" and evolve.setup(d)["env"] == {"AWL_PLAN": "on"})
    r = subprocess.run([sys.executable, os.path.join(here, "evolve.py"), "show", "zz-never-made"], capture_output=True, text=True)
    check("a command on a state that does not exist makes none", r.returncode != 0 and not os.path.exists(os.path.join(here, "evolve", "zz-never-made")))
finally:
    shutil.rmtree(d)
    if os.path.exists(os.path.join(here, "evolve", "zz-never-made")):  # a check above failed: leave no state behind
        shutil.rmtree(os.path.join(here, "evolve", "zz-never-made"))


def cells(pairs):
    """pairs: {task: (pass, wall[, tokens])} -> a paired-run task map."""
    out = {}
    for task, v in pairs.items():
        tok = v[2] if len(v) > 2 else 0
        out[task] = evolve.task_cell(v[0], v[1], tok)
    return out


def pair_run(best, cand):
    return evolve.paired_maps(cells(best), cells(cand))


# Verdicts from fixture paired results. Confounded: one run, disagreeing reruns, or a gap the rerun did not repeat.
base = {"a": (True, 100), "b": (False, 50), "c": (True, 40)}
one_better = pair_run(base, {"a": (True, 90), "b": (True, 50), "c": (True, 40)})
check("one run that recovers a task is confounded (only one run backs it)", evolve.verdict([one_better]) == "confounded")
check("one run with the same passes and a large wall drop is still confounded",
      evolve.verdict([pair_run(base, {"a": (True, 50), "b": (False, 20), "c": (True, 20)})]) == "confounded")
check("recoveries name the task the candidate passed and the best failed", one_better["recoveries"] == ["b"] and one_better["regressions"] == [])
check("a prompt with no trailing newline still diffs line by line",
      "-old" in evolve.prompt_diff("keep\nold", "keep\nnew") and "+new" in evolve.prompt_diff("keep\nold", "keep\nnew")
      and "old+new" not in evolve.prompt_diff("keep\nold", "keep\nnew"))

helped_pass = [pair_run(base, {"a": (True, 100), "b": (True, 50), "c": (True, 40)}),
               pair_run(base, {"a": (True, 98), "b": (True, 51), "c": (True, 39)})]
check("both runs recover the same task: helped", evolve.verdict(helped_pass) == "helped")
check("pooled recoveries keep that task", evolve.pooled_recoveries(helped_pass) == ["b"] and evolve.pooled_regressions(helped_pass) == [])

hurt_pass = [pair_run({"a": (True, 100), "b": (True, 50)}, {"a": (True, 100), "b": (False, 50)}),
             pair_run({"a": (True, 90), "b": (True, 40)}, {"a": (True, 91), "b": (False, 41)})]
check("both runs lose the same task: hurt", evolve.verdict(hurt_pass) == "hurt")
check("pooled regressions keep that task", evolve.pooled_regressions(hurt_pass) == ["b"])

helped_wall = [pair_run({"a": (True, 100), "b": (True, 100)}, {"a": (True, 90), "b": (True, 90)}),
               pair_run({"a": (True, 100), "b": (True, 100)}, {"a": (True, 92), "b": (True, 92)})]
check("same passes, both runs >= 5% faster: helped", evolve.verdict(helped_wall) == "helped")
hurt_wall = [pair_run({"a": (True, 100), "b": (True, 100)}, {"a": (True, 110), "b": (True, 110)}),
             pair_run({"a": (True, 100), "b": (True, 100)}, {"a": (True, 108), "b": (True, 108)})]
check("same passes, both runs >= 5% slower: hurt", evolve.verdict(hurt_wall) == "hurt")

even = [pair_run({"a": (True, 100), "b": (True, 80)}, {"a": (True, 98), "b": (True, 81)}),
        pair_run({"a": (True, 100), "b": (True, 80)}, {"a": (True, 101), "b": (True, 79)})]
check("same passes, both runs inside the 5% band: no effect", evolve.verdict(even) == "no effect")

disagree = [pair_run(base, {"a": (True, 90), "b": (True, 40), "c": (True, 30)}),
            pair_run({"a": (True, 80), "b": (True, 40), "c": (True, 30)}, {"a": (True, 80), "b": (False, 40), "c": (True, 30)})]
check("first run better, rerun worse: confounded", evolve.verdict(disagree) == "confounded")
check("disagreeing runs still list each run's recoveries and regressions",
      disagree[0]["recoveries"] == ["b"] and disagree[1]["regressions"] == ["b"])
check("a task that flipped across runs stays on the record's recoveries and regressions",
      evolve.pooled_recoveries(disagree) == ["b"] and evolve.pooled_regressions(disagree) == ["b"])

unreproduced = [pair_run({"a": (True, 100), "b": (True, 100)}, {"a": (True, 90), "b": (True, 90)}),
                pair_run({"a": (True, 100), "b": (True, 100)}, {"a": (True, 99), "b": (True, 98)})]
check("first run faster, rerun inside the 5% band: confounded (inside rerun noise)", evolve.verdict(unreproduced) == "confounded")

mismatch = [pair_run({"a": (True, 10)}, {"a": (True, 9)}),
            evolve.paired_maps(cells({"a": (True, 10)}), cells({"b": (True, 9)}))]
check("a rerun on other tasks is confounded", evolve.verdict(mismatch) == "confounded")

tok_best = {"a": (True, 10, 1000), "b": (True, 10, 1000)}
tok_less = {"a": (True, 20, 900), "b": (True, 20, 900)}
check("tokens: both runs >= 5% fewer tokens at the same passes is helped",
      evolve.verdict([pair_run(tok_best, tok_less), pair_run(tok_best, tok_less)], "tokens") == "helped")
check("tokens: wall time does not decide the verdict",
      evolve.verdict([pair_run(tok_best, tok_less), pair_run(tok_best, tok_less)], "wall") == "hurt")

kept = {"cue": "slow finish", "lesson": "shorten the last reply", "evidence": "record 2: both runs faster", "confidence": "medium, two agreeing runs"}
conf_only = {"cue": "x", "lesson": "y", "evidence": "record 1: one noisy win", "confidence": "low"}
recs = [{"id": 1, "verdict": "confounded"}, {"id": 2, "verdict": "helped"}]
check("an entry that cites only a confounded record is dropped", evolve.keep_entry(conf_only, recs) is None)
check("an entry that cites a helped record is kept", evolve.keep_entry(kept, recs) == kept)
check("an entry that cites a missing record is dropped",
      evolve.keep_entry({**kept, "evidence": "record 9: nothing"}, recs) is None)
check("NO_ENTRY writes no distilled entry", evolve.parse_entry("NO_ENTRY") is None)
parsed = evolve.parse_entry("<cue>c</cue>\n<lesson>l</lesson>\n<evidence>record 2</evidence>\n<confidence>high, both runs</confidence>")
check("a complete distilled block is parsed", parsed == {"cue": "c", "lesson": "l", "evidence": "record 2", "confidence": "high, both runs"})
check("a block missing confidence is dropped", evolve.parse_entry("<cue>c</cue><lesson>l</lesson><evidence>record 2</evidence>") is None)

d = tempfile.mkdtemp()
try:
    src = os.path.join(here, "evolve", "nanbeige")
    for name in ("start.txt", "best.txt", "log.jsonl", "lessons.md"):
        shutil.copy(os.path.join(src, name), os.path.join(d, name))
    shutil.copytree(os.path.join(src, "cand"), os.path.join(d, "cand"))
    evolve.migrate_lessons(d)
    migrated = evolve.read_lessons(d)
    check("nanbeige log migrates to two lesson records", len(migrated) == 2)
    check("nanbeige step 1: first run recovered refactor, rerun lost it: confounded",
          migrated[0]["verdict"] == "confounded" and "refactor" in migrated[0]["runs"][0]["recoveries"]
          and "refactor" in migrated[0]["runs"][1]["regressions"]
          and "refactor" in migrated[0]["recoveries"] and "refactor" in migrated[0]["regressions"])
    check("nanbeige step 1 stores the prompt diff", "fix the code" in migrated[0]["edit"] or "Check your work" in migrated[0]["edit"])
    check("nanbeige step 2: both runs faster at 6/6: helped", migrated[1]["verdict"] == "helped" and migrated[1]["adopted"])
    stamp = open(os.path.join(d, "lessons.jsonl")).read()
    evolve.migrate_lessons(d)
    check("migrate runs once: a second call leaves lessons.jsonl unchanged", open(os.path.join(d, "lessons.jsonl")).read() == stamp)

    md_only = tempfile.mkdtemp()
    try:
        open(os.path.join(md_only, "lessons.md"), "w").write("- rejected (one noisy line): pass 5->6\n- ADOPTED (kept): pass 6->6\n")
        evolve.migrate_lessons(md_only)
        md_recs = evolve.read_lessons(md_only)
        check("lessons.md without a log becomes confounded records",
              len(md_recs) == 2 and all(r["verdict"] == "confounded" for r in md_recs) and md_recs[1]["adopted"])
    finally:
        shutil.rmtree(md_only)

    # Proposer view: every distilled entry, plus the last N records, not a 4000-char tail.
    view = tempfile.mkdtemp()
    try:
        recs = []
        for i in range(1, 13):
            rec = evolve.make_record(i, f"edit {i}", f"diff {i}", False, [pair_run(base, base), pair_run(base, base)], "wall")
            rec["verdict"] = "no effect"
            if i == 1:
                rec["entry"] = {"cue": "old cue", "lesson": "keep this", "evidence": "record 1", "confidence": "low, old"}
            recs.append(rec)
        evolve.write_lessons(view, recs)
        text = evolve.render_lessons(view, n=10)
        recent = text.split("Last 10 records:", 1)[1]
        check("proposer sees a distilled entry from a record outside the last N", "old cue" in text and "keep this" in text)
        check("proposer sees the last N records", "record 3:" in recent and "record 12:" in recent)
        check("proposer does not see a record older than the last N", "record 1:" not in recent and "record 2:" not in recent)
        check("proposer view is not the tail of a text file", "lessons.md" not in text)
    finally:
        shutil.rmtree(view)
finally:
    shutil.rmtree(d)

sys.exit(1 if fails else 0)
