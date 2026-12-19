#!/usr/bin/env python3
"""Offline checks for arena/evolve.py: the adopt rule, settings, context logs and the proposer paths.

    python3 arena/test_evolve.py
"""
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
    check("the context folder is NAME/ctx/STEP", folder == os.path.join(d, "ctx", "1") and os.path.isdir(folder))
    check("the context folder holds the prompt, lessons and result rows",
          open(os.path.join(folder, "prompt.txt")).read() == BEST
          and open(os.path.join(folder, "lessons.md")).read() == "- none yet\n"
          and json.load(open(os.path.join(folder, "results.json")))[0]["task"] == "alpha")
    pass_log = os.path.join(folder, "awl-alpha-0.log")
    fail_log = os.path.join(folder, "awl-beta-0.log")
    check("a passing run's log is written to the context folder",
          os.path.exists(pass_log) and "PASS_UNIQUE_STEP" in open(pass_log).read())
    check("a failing run's early step is in the context log, not only its tail",
          os.path.exists(fail_log) and "FAIL_EARLY_STEP" in open(fail_log).read())
    ev = evolve.evidence(rows, rundir)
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

sys.exit(1 if fails else 0)
