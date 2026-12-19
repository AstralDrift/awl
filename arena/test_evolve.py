#!/usr/bin/env python3
"""Offline checks for arena/evolve.py's decision rule, settings, paired reporting and trigger check: python3 arena/test_evolve.py"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import evolve  # noqa: E402
import mine as mine_mod  # noqa: E402

fails = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + (f": {detail}" if detail and not cond else ""))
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

base_rows = [row("flaky", False, 10, 100, 10), row("calc", True, 10, 100, 10), row("server", True, 10, 100, 10)]
cand_rows = [row("flaky", True, 10, 100, 10), row("calc", False, 10, 100, 10), row("server", True, 10, 100, 10)]
rec, reg = evolve.paired(base_rows, cand_rows)
check("paired names the recovery", rec == ["flaky"], str(rec))
check("paired names the regression", reg == ["calc"], str(reg))
check("pair_note lists both sides", evolve.pair_note(base_rows, cand_rows) == "recoveries: flaky; regressions: calc")
same = evolve.paired(base_rows, base_rows)
check("no recovery when the arms match", same == ([], []))
rep_a = [dict(row("flaky", False, 10, 100, 10), rep=1)]
rep_b = [dict(row("flaky", True, 10, 100, 10), rep=1)]
check("a repeated task is labelled with its rep", evolve.paired(rep_a, rep_b)[0] == ["flaky#1"])

# trigger_check uses mine.hit_names on real session dicts from load_session; build tiny ones.
td = tempfile.mkdtemp()
try:
    def write_clean(name, cwd):
        p = os.path.join(td, name)
        rows = [
            {"awl": "0.1.0", "model": "m", "cwd": cwd},
            {"awl": "start", "t": "t", "ui": "print", "model": "m"},
            {"role": "user", "content": "x"},
            {"role": "assistant", "content": "", "tool_calls": [
                {"id": "c1", "type": "function", "function": {"name": "bash", "arguments": "{\"command\":\"true\"}"}}]},
            {"awl": "tool", "t": "t", "tool": "bash", "status": "ok"},
            {"role": "tool", "tool_call_id": "c1", "content": "(no output)"},
            {"role": "assistant", "content": "done"},
            {"awl": "end", "t": "t", "outcome": "done", "ms": 1},
        ]
        with open(p, "w") as f:
            for r in rows:
                f.write(json.dumps(r) + "\n")
        s = mine_mod.load_session(p)
        s["verdict"] = True
        return s

    def write_reread(name, cwd):
        p = os.path.join(td, name)
        rows = [
            {"awl": "0.1.0", "model": "m", "cwd": cwd},
            {"awl": "start", "t": "t", "ui": "print", "model": "m"},
            {"role": "user", "content": "x"},
            {"role": "assistant", "content": "", "tool_calls": [
                {"id": "c1", "type": "function",
                 "function": {"name": "edit", "arguments": "{\"path\":\"a.py\",\"old_string\":\"a\",\"new_string\":\"b\"}"}}]},
            {"awl": "tool", "t": "t", "tool": "edit", "status": "ok"},
            {"role": "tool", "tool_call_id": "c1", "content": "edited a.py at line 1 (-1 +1 lines)"},
            {"role": "assistant", "content": "", "tool_calls": [
                {"id": "c2", "type": "function",
                 "function": {"name": "read", "arguments": "{\"path\":\"a.py\"}"}}]},
            {"awl": "tool", "t": "t", "tool": "read", "status": "ok"},
            {"role": "tool", "tool_call_id": "c2", "content": "1→ b"},
            {"role": "assistant", "content": "done"},
            {"awl": "end", "t": "t", "outcome": "done", "ms": 1},
        ]
        with open(p, "w") as f:
            for r in rows:
                f.write(json.dumps(r) + "\n")
        s = mine_mod.load_session(p)
        s["verdict"] = True
        return s

    clean_a, clean_b = write_clean("a.jsonl", "/tmp/a"), write_clean("b.jsonl", "/tmp/b")
    check("trigger check passes when passing runs are clean", evolve.trigger_check([clean_a, clean_b])[0] is True)
    r1, r2, r3 = write_reread("r1.jsonl", "/tmp/r1"), write_reread("r2.jsonl", "/tmp/r2"), write_clean("c.jsonl", "/tmp/c")
    bad = evolve.trigger_check([r1, r2, r3])
    check("trigger check fails when a detector fires on most passing runs",
          bad is not None and bad[0] is False and bad[1] == "re-read" and bad[2] == 2, str(bad))
    check("trigger check skips with one passing run", evolve.trigger_check([clean_a]) is None)
    check("failed runs do not count as passing", evolve.trigger_check(
        [dict(clean_a, verdict=False), dict(clean_b, verdict=False), clean_a]) is None)
    rundir = os.path.join(td, "ts1")
    os.makedirs(os.path.join(rundir, "sessions"))
    src = os.path.join(td, "a.jsonl")
    # rewrite cwd so sessions_for can match ts and harness-task-rep
    rows = [json.loads(l) for l in open(src)]
    rows[0]["cwd"] = "/tmp/awl-arena/ts1/awl-flaky-0"
    with open(os.path.join(rundir, "sessions", "run.jsonl"), "w") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")
    found = evolve.sessions_for([{"harness": "awl", "task": "flaky", "rep": 0, "success": True}], rundir)
    check("sessions_for finds a run by workdir", len(found) == 1 and found[0]["verdict"] is True, str(found))
finally:
    shutil.rmtree(td)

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

sys.exit(1 if fails else 0)
