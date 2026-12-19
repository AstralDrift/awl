#!/usr/bin/env python3
"""Offline check for arena/tb_report.py on made-up Harbor jobs: python3 arena/test_tb_report.py

Two run names, three attempts per task over two benchmarks (TB 2.1 and DeepSWE folders), errors
and timeouts: every attempt counts (not only the last), errors stay out of the score, and the
leaderboard-style table gives the macro average and the paired comparison.
"""
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
fails = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else f": {detail}"))
    fails += not cond


def trial(jobdir, task, i, mark):
    d = os.path.join(jobdir, f"{task}__{i}")
    os.makedirs(d)
    r = {"task_name": task, "started_at": "2026-12-19T00:00:00Z", "finished_at": "2026-12-19T00:01:00Z",
         "agent_execution": {"started_at": "2026-12-19T00:00:00Z", "finished_at": "2026-12-19T00:01:00Z"}}
    if mark == "pass":
        r["verifier_result"] = {"rewards": {"reward": 1}}
    elif mark == "-":
        r["verifier_result"] = {"rewards": {"reward": 0}}
    elif mark == "T":
        r["verifier_result"] = {"rewards": {"reward": 0}}
        r["exception_info"] = {"exception_type": "AgentTimeoutError"}
    else:  # E: an error before the tests ran
        r["exception_info"] = {"exception_type": "DockerError"}
    json.dump(r, open(os.path.join(d, "result.json"), "w"))


with tempfile.TemporaryDirectory() as tb:
    for t in ("t1", "t2", "t3", "t4"):
        os.makedirs(os.path.join(tb, "tb21", "terminal-bench-2-1", t))
    for t in ("s1", "s2"):
        os.makedirs(os.path.join(tb, "deepswe", "deep-swe-1-1", t))
    plan = {
        "awl-1219-000000": {"t1": ["pass"] * 3, "t2": ["pass", "-", "pass"], "t3": ["-", "T", "-"],
                            "t4": ["pass", "E", "pass"], "s1": ["pass", "pass", "-"], "s2": ["-"] * 3},
        "mini-swe-agent-1219-000000": {"t1": ["pass"] * 3, "t2": ["-"] * 3, "t3": ["-"] * 3,
                                       "t4": ["pass"] * 3, "s1": ["-"] * 3, "s2": ["-"] * 3},
    }
    for job, tasks in plan.items():
        jd = os.path.join(tb, "jobs", job)
        for t, marks in tasks.items():
            for i, m in enumerate(marks):
                trial(jd, t, i, m)
    os.makedirs(os.path.join(tb, "proxy"))
    out = subprocess.run([sys.executable, os.path.join(HERE, "tb_report.py"), *plan], capture_output=True, text=True,
                         env={**os.environ, "TB_RESULTS": tb}).stdout
    print(out)
    row = next((ln for ln in out.splitlines() if ln.startswith("t2 ")), "")
    check("a cell counts every attempt", "2/3" in row, row)
    row = next((ln for ln in out.splitlines() if ln.startswith("t4 ")), "")
    check("an error is left out of a cell's attempts and named", "2/2 1E" in row, row)
    line = next((ln for ln in out.splitlines() if ln.startswith("awl-1219")), "")
    check("the pass line counts all attempts, errors apart", "9/17 pass" in line and "1 timeouts" in line and "1 errors left out" in line, line)
    board = out.split("leaderboard does")[-1] if "leaderboard does" in out else ""
    awl = next((ln for ln in board.splitlines() if ln.startswith("awl ")), "")
    # TB 2.1: (1 + 2/3 + 0 + 1) / 4 = 66.7%; DeepSWE: (2/3 + 0) / 2 = 33.3%; macro 50.0%
    check("per-benchmark resolve rates and their macro average", "50.0%" in awl and "TB 2.1 66.7% (4 tasks)" in awl and "DeepSWE 33.3% (2 tasks)" in awl, awl)
    mini = next((ln for ln in board.splitlines() if ln.startswith("mini-swe-agent ")), "")
    check("the second run name is compared with the first, paired", "vs awl:" in mini and "points" in mini, mini)
    out2 = subprocess.run([sys.executable, os.path.join(HERE, "tb_report.py"), "--ref", "mini-swe-agent", *plan],
                          capture_output=True, text=True, env={**os.environ, "TB_RESULTS": tb}).stdout
    awl2 = next((ln for ln in out2.split("leaderboard does")[-1].splitlines() if ln.startswith("awl ")), "")
    check("--ref picks the run name to compare with", "vs mini-swe-agent:" in awl2, awl2)

sys.exit(1 if fails else 0)
