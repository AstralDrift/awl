#!/usr/bin/env python3
"""Offline checks for arena/evolve.py's decision rule, settings and --k control flow: python3 arena/test_evolve.py"""
import glob
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
from contextlib import redirect_stdout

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
    homes = os.path.join(td, "homes")
    own = os.path.join(homes, "ts1", "awl-flaky-0.home", ".local/state/awl-arena/awl/awl/sessions")
    os.makedirs(own)
    os.rename(os.path.join(rundir, "sessions", "run.jsonl"), os.path.join(own, "run.jsonl"))
    was, evolve.RUN_HOMES = evolve.RUN_HOMES, homes
    found = evolve.sessions_for([{"harness": "awl", "task": "flaky", "rep": 0, "success": True}], rundir)
    evolve.RUN_HOMES = was
    check("sessions_for finds a session in the run's own home", len(found) == 1 and found[0]["verdict"] is True, str(found))
finally:
    shutil.rmtree(td)

here = os.path.dirname(os.path.abspath(__file__))
d = tempfile.mkdtemp()
try:
    check("a state from before setup.json: wall, no env", evolve.setup(d) == {"objective": "wall", "env": {}})
    bads = (["--env", "PATH=/x"], ["--env", "AWL_SYSTEM=f"], ["--env", "AWL_URL=http://x"], ["--env", "AWL_THINKING"],
            ["--env", "AWL_THINKING=off", "--env", "AWL_THINKING=on"], ["--env"], ["--objective", "speed"], ["--objective"], ["--timeout", "abc"])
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

check("K=1 is one general candidate", evolve.roles_for(1) == ["general"])
check("K=2 is general then model", evolve.roles_for(2) == ["general", "model"])
check("K=3 alternates, general first", evolve.roles_for(3) == ["general", "model", "general"])
check("KEEP is a composer answer", evolve.is_keep("KEEP") and evolve.is_keep("keep_base") and evolve.is_keep("<prompt>KEEP</prompt>"))
check("a real prompt is not KEEP", not evolve.is_keep("<prompt>Read a tool error before you retry.</prompt>"))
check("KEEP is in the composer prompt", "KEEP is a valid answer" in evolve.COMPOSER and "Adaptation that the evidence does not argue for is a regression." in evolve.COMPOSER)
check("the general role is told what the model role owns", "profile" in evolve.ROLE["general"])
check("the model role is told what the general role owns", "tools, checking, finishing" in evolve.ROLE["model"])
start = evolve.base_prompt()
check("a model edit may add a suffix", evolve.model_prefix(start, start) == start.rstrip())
body = "You are awl, rewritten.\n"
check("a rewritten body is the prefix a later model edit must keep", evolve.model_prefix(start, body) == body.rstrip())

TASKS = ["a", "b"]
STATE = "zz-k-flow"
rundir = tempfile.mkdtemp()


def make_state():
    d = os.path.join(here, "evolve", STATE)
    if os.path.exists(d):
        shutil.rmtree(d)
    os.makedirs(os.path.join(d, "cand"))
    open(os.path.join(d, "best.txt"), "w").write(start)
    open(os.path.join(d, "start.txt"), "w").write(start)
    json.dump({"objective": "wall", "env": {}}, open(os.path.join(d, "setup.json"), "w"))
    rows = [row("a", True, 100, 100, 10), row("b", False, 50, 100, 10)]
    json.dump([rows, rundir], open(os.path.join(d, "best_rows.json"), "w"))
    return d


def tagged(prompt, why="because the runs show it"):
    return f"<rationale>{why}</rationale>\n<prompt>{prompt}</prompt>"


def run_step(reply, scores, extra_argv):
    """One in-process step with a fake proposer and fake probes. reply(msg) -> answer text; scores(prompt) -> rows."""
    asks, probes = [], []

    def fake_ask(upstream, model, messages):
        msg = messages[0]["content"]
        if msg.startswith(evolve.DISTILLER.split("{")[0]):
            return "{}"
        asks.append(msg)
        return reply(msg)

    def fake_arena(prompt_file, tasks, tier, upstream, timeout, repeat=1, extra=None):
        text = open(prompt_file).read()
        probes.append(text)
        return scores(text), rundir

    old = sys.argv, evolve.first_model, evolve.ask_model, evolve.arena
    sys.argv = ["evolve.py", "step", STATE, "--tasks", ",".join(TASKS), "--upstream", "http://evolve.test", *extra_argv]
    evolve.first_model = lambda upstream: "fake"
    evolve.ask_model = fake_ask
    evolve.arena = fake_arena
    buf = io.StringIO()
    try:
        with redirect_stdout(buf):
            evolve.main()
    finally:
        sys.argv, evolve.first_model, evolve.ask_model, evolve.arena = old
    return asks, probes, buf.getvalue()


GENERAL = start.rstrip() + "\nRead a tool error before you retry."
MODEL = start.rstrip() + "\nWhen a check fails, run the check once more."
COMPOSED = start.rstrip() + "\nRead a tool error before you retry.\nWhen a check fails, run the check once more."
REWRITE = "You are awl, a coding agent. Finish quickly."


def base_rows(prompt):
    return [row("a", True, 100, 100, 10), row("b", False, 50, 100, 10)]


def win_rows(prompt):
    return [row("a", True, 80, 100, 10), row("b", True, 40, 100, 10)]


try:
    d = make_state()

    def reply_keep(msg):
        if "Your role: general" in msg:
            return tagged(GENERAL)
        if "Your role: model" in msg:
            return tagged(MODEL)
        if "You compose one" in msg:
            return "KEEP"
        raise AssertionError("unexpected proposer message")

    def scores_keep(prompt):
        if prompt == MODEL:
            return win_rows(prompt)  # a candidate that looks better must still not be adopted on its own
        return base_rows(prompt)

    asks, probes, out = run_step(reply_keep, scores_keep, ["--k", "2"])
    check("--k 2 asks general, then model, then the composer",
          len(asks) == 3 and "Your role: general" in asks[0] and "Your role: model" in asks[1] and "You compose one" in asks[2])
    check("each role prompt names what the other owns",
          "model role" in asks[0] and "general role" in asks[1])
    check("the composer sees both candidates and their contrasts",
          "candidate 1 (general)" in asks[2] and "candidate 2 (model)" in asks[2] and "contrast a:" in asks[2])
    check("KEEP probes the two candidates and does not probe a composition", probes == [GENERAL, MODEL])
    check("KEEP leaves the best prompt unchanged", open(os.path.join(d, "best.txt")).read() == start)
    check("KEEP is recorded", '"event": "keep"' in open(os.path.join(d, "log.jsonl")).read() and "KEEP" in open(os.path.join(d, "lessons.md")).read())
    check("a winning candidate probe does not adopt before compose", "ADOPTED" not in open(os.path.join(d, "lessons.md")).read())

    d = make_state()

    def reply_adopt(msg):
        if "Your role: general" in msg:
            return tagged(GENERAL)
        if "Your role: model" in msg:
            return tagged(MODEL)
        if "You compose one" in msg:
            return tagged(COMPOSED, "both contrasts hold")
        raise AssertionError("unexpected proposer message")

    def scores_adopt(prompt):
        if prompt in (MODEL, COMPOSED):
            return win_rows(prompt)
        return base_rows(prompt)

    asks, probes, out = run_step(reply_adopt, scores_adopt, ["--k", "2"])
    check("a composed prompt that wins is confirmed with a paired rerun",
          probes == [GENERAL, MODEL, COMPOSED, start, COMPOSED])
    pairs = json.loads(open(os.path.join(d, "log.jsonl")).read().splitlines()[-1])["pairs"]
    check("the log names the recoveries of both runs", pairs == "recoveries: b#0, b#1; regressions: none", pairs)
    check("the composed prompt is adopted under the existing rule", open(os.path.join(d, "best.txt")).read() == COMPOSED)
    check("adoption names the composition", "ADOPTED (both contrasts hold)" in open(os.path.join(d, "lessons.md")).read())

    d = make_state()

    def scores_reject(prompt):
        return base_rows(prompt)

    asks, probes, out = run_step(reply_adopt, scores_reject, ["--k", "2"])
    check("a composed prompt that is not better is not rerun", probes == [GENERAL, MODEL, COMPOSED])
    check("a rejected composition leaves the best prompt", open(os.path.join(d, "best.txt")).read() == start)

    d = make_state()

    def reply_model_body(msg):
        if "Your role: general" in msg:
            return tagged(GENERAL)
        if "Your role: model" in msg:
            return tagged(REWRITE)
        if "You compose one" in msg:
            return "KEEP"
        raise AssertionError("unexpected proposer message")

    asks, probes, out = run_step(reply_model_body, base_rows, ["--k", "2"])
    check("a model edit that rewrites the starting prompt is not probed", probes == [GENERAL])
    check("compose still runs from the surviving candidate", "You compose one" in asks[-1] and "rejected" in asks[-1])

    d = make_state()

    def reply_none(msg):
        if "Your role:" in msg:
            return "no prompt here"
        raise AssertionError("compose must not run when no candidate was probed")

    asks, probes, out = run_step(reply_none, base_rows, ["--k", "2"])
    check("with no probed candidate, compose is skipped", probes == [] and all("You compose one" not in m for m in asks))

    d = make_state()
    OLD = start.rstrip() + "\nCheck the result before you finish."

    def reply_old(msg):
        if "Your role:" in msg or "You compose one" in msg:
            raise AssertionError("a step without --k must use the single-edit proposer")
        return tagged(OLD)

    asks, probes, out = run_step(reply_old, base_rows, ["--simple"])
    check("without --k, one proposal and one probe, no compose", len(asks) == 1 and probes == [OLD])

    def stall(r):
        return dict(r, success=False, turns=0, wall_s=300.0, why="stalled (no model request)", timed_out=True)

    # the server stalls the best prompt's run of b, never the candidate's: b says nothing, and a came out the same
    d = make_state()
    json.dump([[row("a", True, 100, 100, 10), stall(row("b", True, 50, 0, 0))], rundir], open(os.path.join(d, "best_rows.json"), "w"))

    def scores_stall(prompt):
        return [row("a", True, 100, 100, 10), row("b", True, 50, 100, 10) if prompt == OLD else stall(row("b", True, 50, 0, 0))]

    asks, probes, out = run_step(reply_old, scores_stall, ["--simple"])
    check("a stall of the best prompt does not make a candidate better", open(os.path.join(d, "best.txt")).read() == start and probes[-1] == OLD, probes)
    check("a stored result with a stalled run is measured again", probes[0] == start, probes)
    check("a stalled run is not shown to the proposer as a failure", "FAIL" not in asks[0], asks[0][-600:])

    d = make_state()  # the candidate wins the probe, and the rerun that has to confirm it stalls on the task it won
    ran = []

    def scores_stall_rerun(prompt):
        ran.append(prompt)
        rs = win_rows(prompt) if prompt == OLD else base_rows(prompt)
        return [rs[0], stall(rs[1])] if ran.count(OLD) == 2 else rs

    asks, probes, out = run_step(reply_old, scores_stall_rerun, ["--simple"])
    check("a rerun that stalled on a task does not confirm a candidate", probes == [OLD, start, OLD] and open(os.path.join(d, "best.txt")).read() == start, probes)

    d = make_state()  # the candidate wins the probe, and the rerun shows no difference
    ran = []

    def scores_even_rerun(prompt):
        ran.append(prompt)
        return win_rows(prompt) if ran == [OLD] else base_rows(prompt)

    run_step(reply_old, scores_even_rerun, ["--simple"])
    pairs = json.loads(open(os.path.join(d, "log.jsonl")).read().splitlines()[-1])["pairs"]
    check("a rerun without a recovery leaves the first run's in the log", pairs == "recoveries: b#0; regressions: none", pairs)

    d = make_state()  # every run of the candidate stalls: no result, so no lesson either
    asks, probes, out = run_step(reply_old, lambda p: [stall(r) for r in base_rows(p)], ["--simple"])
    check("a probe that stalled throughout is logged and teaches nothing", "every run stalled" in open(os.path.join(d, "log.jsonl")).read()
          and "rejected" not in evolve.lessons_text(d), evolve.lessons_text(d))

    d = make_state()

    def reply_k1(msg):
        if "Your role: general" in msg:
            return tagged(GENERAL)
        if "You compose one" in msg:
            return tagged(GENERAL, "the general edit holds")
        raise AssertionError("K=1 does not ask the model role")

    def scores_k1(prompt):
        return win_rows(prompt) if prompt == GENERAL else base_rows(prompt)

    asks, probes, out = run_step(reply_k1, scores_k1, ["--k", "1"])
    check("--k 1 asks general, probes it, composes, then probes the composition",
          len(asks) == 2 and probes[:2] == [GENERAL, GENERAL])

    for bad in (["--k"], ["--k", "0"], ["--k", "abc"], ["--k", "-1"]):
        r = subprocess.run([sys.executable, os.path.join(here, "evolve.py"), "step", "zz-never-made", *bad], capture_output=True, text=True)
        check(f"refused: step {' '.join(bad)}", r.returncode != 0 and "Traceback" not in r.stderr
              and not os.path.exists(os.path.join(here, "evolve", "zz-never-made")))
    r = subprocess.run([sys.executable, os.path.join(here, "evolve.py"), "show", STATE, "--k", "2"], capture_output=True, text=True)
    check("--k is refused on a command that is not step", r.returncode != 0 and "--k is for step" in r.stderr)
finally:
    shutil.rmtree(os.path.join(here, "evolve", STATE), ignore_errors=True)
    shutil.rmtree(rundir, ignore_errors=True)

# --- #127: context folder, passing logs, Plan-mode proposer, --simple. No real model. ---

BEST = "You are a coding agent.\nWork in the repo.\n"
CAND = BEST + "Keep each reply to the result.\n"


def trow(task, ok, turns=3):
    return {"harness": "awl", "task": task, "rep": 0, "success": ok, "why": "" if ok else "check failed",
            "wall_s": 12.0, "turns": turns, "prompt_tokens": 100, "completion_tokens": 20}


def fixture_run(root, logs):
    """A rundir with logs/{awl-TASK-0.log} and the matching result rows."""
    rundir = os.path.join(root, "run")
    os.makedirs(os.path.join(rundir, "logs"))
    rows = []
    for task, ok, body in logs:
        open(os.path.join(rundir, "logs", f"awl-{task}-0.log"), "w").write(body)
        rows.append(trow(task, ok, turns=body.count("\n") or 1))
    return rows, rundir


# --- the leak scan: code that any program may hold is no answer; a checker's values are ---
common = """import subprocess
def setUp(self):
if __name__ == "__main__":
for _ in range(3):
const path = require('node:path');
AssertionError: 3 != 4
python3 - <<'PY'
export PYTHONDONTWRITEBYTECODE=1
"""
check("a log with ordinary code passes the leak scan", evolve.leak_hits(common) == [], evolve.leak_hits(common))
stdlib = open(subprocess.__file__).read() + open(tempfile.__file__).read() + open(shutil.__file__).read()
check("Python's own library passes the leak scan", evolve.leak_hits(stdlib) == [], evolve.leak_hits(stdlib))
for task in evolve.TUNE:  # a run may name any file it is given
    setup = os.path.join(here, "tasks", task, "setup")
    named = "\n".join("read " + os.path.relpath(os.path.join(p, f), setup) for p, _, fs in os.walk(setup) for f in fs)
    check(f"a log that names the files of {task} passes the leak scan", named != "" and evolve.leak_hits(named) == [], evolve.leak_hits(named))
check("the leak scan still refuses a file name that is a task's answer", evolve.leak_hits("grep: pkg3/mod5/f15.py") != [])
for what, text in (("a hidden test's literal", "closing balance: -50.00"), ("a hidden test's expected value", "CHECK(s.min == -5 && s.max == -1 && s.mean == -3);"),
                   ("the canary", evolve.CANARY)):
    check(f"the leak scan still refuses {what}", evolve.leak_hits("a log\n" + text) != [])
for name in ("hidden_expected.txt", "golden.txt"):
    for path in glob.glob(os.path.join(here, "tasks", "*", name)):
        missed = [l for l in open(path).read().splitlines() if len(l.strip()) >= 8 and not evolve.leak_hits(l)]
        check(f"the leak scan refuses every line of {os.path.relpath(path, here)}", missed == [], missed[:3])

# --- a fresh clone has no arena/results: the first run makes it ---
clone = tempfile.mkdtemp()
real_root = evolve.ROOT
try:
    open(os.path.join(clone, "run.py"), "w").write(
        "import os\nopen(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'results', 'r1.jsonl'), 'w').write('{\"task\": \"a\"}\\n')\n")
    evolve.ROOT = clone
    try:
        got = evolve.arena("best.txt", ["a"], "t3", "http://evolve.test", 9)
    except OSError as e:
        got = e
    check("a run works without arena/results", got == ([{"task": "a"}], os.path.join(clone, "results", "r1")), got)
finally:
    evolve.ROOT = real_root
    shutil.rmtree(clone)

raised = False
try:
    evolve.clip_log("x" * 20_000, cap=9_999)
except ValueError:
    raised = True
check("a log cap under 10,000 characters is refused", raised)
short = "head\nmiddle\ntail\n"
check("a log under the cap is kept whole", evolve.clip_log(short) == short)
long_log = "HEADMARK\n" + ("m" * 60_000) + "\nTAILMARK\n"
clipped = evolve.clip_log(long_log)
check("a long log keeps head and tail with a marker",
      clipped.startswith("HEADMARK\n") and clipped.endswith("\nTAILMARK\n") and "characters omitted" in clipped
      and len(clipped) >= evolve.LOG_FLOOR and "HEADMARK" in clipped and clipped.count("m") < 60_000)

work = tempfile.mkdtemp()
saved_bin = os.environ.get("AWL_BIN")
saved_system = os.environ.get("AWL_SYSTEM")
try:
    pass_body = "PASS_UNIQUE_STEP read the failing check, then edit\n" + ("ok line\n" * 4)
    fail_early = "FAIL_EARLY_STEP rewrote the test instead of the code\n"
    fail_body = fail_early + ("later noise\n" * 80) + "gave up\n"
    rows, rundir = fixture_run(work, [("alpha", True, pass_body), ("beta", False, fail_body)])
    d = os.path.join(work, "state")
    os.makedirs(d)
    open(os.path.join(d, "lessons.md"), "w").write("- none yet\n")
    folder = evolve.write_ctx(d, 1, BEST, rows, rundir)
    check("the context folder holds the prompt, lessons and result rows",
          open(os.path.join(folder, "prompt.txt")).read() == BEST
          and open(os.path.join(folder, "lessons.md")).read() == "- none yet\n"
          and json.load(open(os.path.join(folder, "results.json")))[0]["task"] == "alpha")
    leaky = [dict(r, why="closing balance: -50.00") for r in rows]  # a checker's last line, from tasks/wrongfix
    try:
        folder = evolve.write_ctx(d, 1, BEST, leaky, rundir)
        shown = json.load(open(os.path.join(folder, "results.json")))
    except SystemExit as e:
        shown = str(e)
    check("the checker's failure text does not reach the context folder, and does not stop the step",
          isinstance(shown, list) and len(shown) == 2 and not any("why" in r for r in shown), shown)
    ev = evolve.evidence(rows, rundir)
    check("--simple evidence numbers the runs one by one", "PASS task 1:" in ev and "FAIL task 2:" in ev, ev[:200])
    check("--simple evidence includes a passing run's transcript", "PASS_UNIQUE_STEP" in ev and "PASS task" in ev)
    check("--simple evidence still includes a failing run", "FAIL task" in ev and "gave up" in ev)

    rec_path = os.path.join(work, "plan.json")
    fake = os.path.join(work, "fake-awl")
    open(fake, "w").write("""#!/usr/bin/env python3
import json, os, sys
prompt = open("prompt.txt").read().rstrip() + "\\nKeep each reply to the result.\\n"
rec = {
    "cwd": os.getcwd(),
    "mode": os.environ.get("AWL_MODE"),
    "settings": os.environ.get("AWL_SETTINGS"),
    "url": os.environ.get("AWL_URL"),
    "model": os.environ.get("AWL_MODEL"),
    "system": os.environ.get("AWL_SYSTEM"),
    "argv": sys.argv[1:],
    "files": sorted(os.listdir(".")),
    "pass_log": open("awl-alpha-0.log").read() if os.path.exists("awl-alpha-0.log") else "",
    "fail_log": open("awl-beta-0.log").read() if os.path.exists("awl-beta-0.log") else "",
    "task": sys.argv[sys.argv.index("-p") + 1] if "-p" in sys.argv else "",
}
open(os.environ["EVOLVE_FAKE_REC"], "w").write(json.dumps(rec))
print(json.dumps({"response": "<rationale>the fail rewrote a test at FAIL_EARLY_STEP</rationale>\\n<prompt>" + prompt + "</prompt>"}))
""")
    os.chmod(fake, 0o755)
    os.environ["AWL_BIN"] = fake
    os.environ["EVOLVE_FAKE_REC"] = rec_path
    os.environ["AWL_SYSTEM"] = "/tmp/should-not-reach-the-proposer"

    def no_model(*_a, **_k):
        raise AssertionError("a real model was called")

    got, err = evolve.propose(d, "http://127.0.0.1:9", "fake-model", BEST, rows, rundir, simple=False, ask=no_model)
    rec = json.load(open(rec_path))
    check("the Plan-mode proposer returns the parsed prompt", got is not None and got[0].strip() == CAND.strip() and err == "")
    check("the Plan-mode proposer runs awl in plan mode in the context folder",
          rec["mode"] == "plan" and rec["cwd"] == os.path.join(d, "ctx", "2")
          and rec["url"] == "http://127.0.0.1:9" and rec["model"] == "fake-model")
    check("the Plan-mode proposer runs without the user's settings file", rec["settings"] == "off", rec)
    check("the Plan-mode proposer is not given the evolving system prompt", rec["system"] is None)
    check("the Plan-mode proposer can read the passing and failing logs",
          "PASS_UNIQUE_STEP" in rec["pass_log"] and "FAIL_EARLY_STEP" in rec["fail_log"])
    check("the Plan-mode task asks for the same rationale and prompt tags",
          "<rationale>" in rec["task"] and "<prompt>" in rec["task"] and "--output-format" in rec["argv"])
    check("the Plan-mode task does not paste the run logs", "PASS_UNIQUE_STEP" not in rec["task"])

    simple_msg = []

    def fake_ask(_upstream, _model, messages):
        simple_msg.append(messages[0]["content"])
        return f"<rationale>the pass finished after one edit</rationale>\n<prompt>{CAND}</prompt>"

    os.environ["AWL_BIN"] = "/no/such/awl"
    got, err = evolve.propose(d, "http://127.0.0.1:9", "fake-model", BEST, rows, rundir, simple=True, ask=fake_ask, plan=no_model)
    check("--simple uses the single-message path and a fake ask, not awl",
          got is not None and got[0].strip() == CAND.strip() and err == "" and simple_msg)
    check("--simple pastes the passing run into the message", simple_msg and "PASS_UNIQUE_STEP" in simple_msg[0])
    check("each propose writes the next context step", os.path.isdir(os.path.join(d, "ctx", "3")))

    os.environ["AWL_BIN"] = fake
    bad, why = evolve.propose(d, "http://x", "m", BEST, rows, rundir, simple=True,
                              ask=lambda *_: "no tags here")
    check("a reply with no <prompt> is rejected", bad is None and "no <prompt>" in why)
finally:
    if saved_bin is None:
        os.environ.pop("AWL_BIN", None)
    else:
        os.environ["AWL_BIN"] = saved_bin
    if saved_system is None:
        os.environ.pop("AWL_SYSTEM", None)
    else:
        os.environ["AWL_SYSTEM"] = saved_system
    os.environ.pop("EVOLVE_FAKE_REC", None)
    shutil.rmtree(work)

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

        # a pasted message has room for less: every entry, then whole records from the newest back
        for rec in recs:
            rec["edit"] = f"start of edit {rec['id']}\n" + "x" * 700 + f"\nend of edit {rec['id']}"
        evolve.write_lessons(view, recs)
        asked = []

        def note_ask(_upstream, _model, messages):
            asked.append(messages[0]["content"])
            return "KEEP"

        real_ask, evolve.ask_model = evolve.ask_model, note_ask
        try:
            evolve.propose(view, "http://x", "m", BEST, [], view, simple=True)
            evolve.propose_role(view, "http://x", "m", "general", BEST, BEST, [], view)
            evolve.compose(view, "http://x", "m", BEST, [], view, [])
        finally:
            evolve.ask_model = real_ask
        for who, msg in zip(("--simple", "a --k role", "the composer"), asked, strict=True):
            check(f"{who} gets an old distilled entry", "keep this" in msg)
            check(f"{who} gets the newest records whole", all(f"{end} of edit {i}\n" in msg for i in (11, 12) for end in ("start", "end"))
                  and msg.count("start of edit") == msg.count("end of edit") < 10)
        short = evolve.lessons_text(view, evolve.LESSONS_CAP)
        check("the pasted lessons keep their limit", len(short) <= evolve.LESSONS_CAP, len(short))
        recs[-1]["edit"] = "start of a long edit\n" + "x" * 9000
        evolve.write_lessons(view, recs)
        short = evolve.lessons_text(view, evolve.LESSONS_CAP)
        check("a newest record over the limit is cut at its end", "keep this" in short and "start of a long edit" in short
              and len(short) == evolve.LESSONS_CAP, len(short))
        bad = []
        for size in range(evolve.LESSONS_CAP - 200, evolve.LESSONS_CAP + 100):
            recs[0]["entry"]["lesson"] = "y" * size
            evolve.write_lessons(view, recs)
            short = evolve.lessons_text(view, evolve.LESSONS_CAP)
            if "y" * size not in short or not ("\nLast 1 records:\n" in short or short.endswith("\nRecords: left out, the entries fill the space")):
                bad.append((size, short[-50:]))
        check("entries that fill the limit stay whole, and a missing record is said", bad == [], bad[:1] + bad[-1:])
    finally:
        shutil.rmtree(view)
finally:
    shutil.rmtree(d)

sys.exit(1 if fails else 0)
