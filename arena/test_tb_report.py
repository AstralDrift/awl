#!/usr/bin/env python3
"""Offline check for arena/tb_report.py on made-up Harbor jobs: python3 arena/test_tb_report.py

Two run names, three attempts per task over two benchmarks (TB 2.1 and DeepSWE folders), errors
and timeouts: every attempt counts (not only the last), errors stay out of the score, and the
leaderboard-style table gives the macro average and the paired comparison.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
fails = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else f": {detail}"))
    fails += not cond


DATASET = {"t": ("tb21", "terminal-bench-2-1"), "s": ("deepswe", "deep-swe-1-1"), "o": ("tb2", "terminal-bench")}


def trial(jobdir, task, i, mark, org=None, ds=None, root="/home/me/awl/arena/results/tb"):
    d = os.path.join(jobdir, f"{task}__{i}")
    os.makedirs(d)
    folder, source = DATASET[ds or task[0]]
    r = {"task_name": f"{org}/{task}" if org else task, "source": source,
         "task_id": {"path": f"{root}/{folder}/{source}/{task}"}, "started_at": "2026-12-19T00:00:00Z", "finished_at": "2026-12-19T00:01:00Z",
         "agent_execution": {"started_at": "2026-12-19T00:00:00Z", "finished_at": "2026-12-19T00:01:00Z"}}
    if mark == "pass":
        r["verifier_result"] = {"rewards": {"reward": 1}}
    elif mark == "-":
        r["verifier_result"] = {"rewards": {"reward": 0}}
    elif mark == "T":
        r["verifier_result"] = {"rewards": {"reward": 0}}
        r["exception_info"] = {"exception_type": "AgentTimeoutError"}
    elif mark in ("EnvironmentStartTimeoutError", "AgentSetupTimeoutError", "AgentTimeoutError", "VerifierTimeoutError"):
        r["exception_info"] = {"exception_type": mark}  # no verifier_result; the first two never started the agent
        if mark in ("EnvironmentStartTimeoutError", "AgentSetupTimeoutError"):
            del r["agent_execution"]
    elif mark == "next":  # a newer Terminal-Bench, named only by its dataset
        r["source"], r["task_id"] = "terminal-bench-2-2", {"path": f"/data/terminal-bench-2-2/{task}"}
        r["verifier_result"] = {"rewards": {"reward": 1}}
    elif mark == "old":  # a result.json from before Harbor recorded the dataset: no source, no task path
        del r["source"], r["task_id"]
        r["verifier_result"] = {"rewards": {"reward": 1}}
    else:  # E: an error before the tests ran
        r["exception_info"] = {"exception_type": "DockerError"}
    json.dump(r, open(os.path.join(d, "result.json"), "w"))


with tempfile.TemporaryDirectory() as tb:
    plan = {
        "awl-1219-000000": {"t1": ["pass"] * 3, "t2": ["pass", "-", "pass"], "t3": ["-", "T", "-"],
                            "t4": ["pass", "E", "pass"], "t5": ["E"] * 3, "s1": ["pass", "pass", "-"], "s2": ["-"] * 3},
        "mini-swe-agent-1219-000000": {"t1": ["pass"] * 3, "t2": ["-"] * 3, "t3": ["-"] * 3,
                                       "t4": ["pass"] * 3, "s1": ["-"] * 3, "s2": ["-"] * 3},
    }
    for job, tasks in plan.items():
        jd = os.path.join(tb, "jobs", job)
        for t, marks in tasks.items():
            for i, m in enumerate(marks):
                # Hub packages name tasks "org/name" in task.toml; the dataset still tells the benchmarks apart
                # awl's checkout sits under a folder named tb21: the dataset name decides, not that folder
                trial(jd, t, i, m, org=("terminal-bench" if t[0] == "t" else "datacurve") if job.startswith("awl") else None,
                      root="/srv/tb21/awl/arena/results/tb")
    # an old single-attempt TB 2.0 job sharing task names with TB 2.1, one from before Harbor wrote the dataset
    old = {"t1": "pass", "t2": "-", "o1": "pass", "t9": "old"}
    for t, m in old.items():
        trial(os.path.join(tb, "jobs", "pi-1101-000000"), t, 0, m, ds="o")
    os.makedirs(os.path.join(tb, "proxy"))
    out = subprocess.run([sys.executable, os.path.join(HERE, "tb_report.py"), *plan], capture_output=True, text=True,
                         env={**os.environ, "TB_RESULTS": tb}).stdout
    print(out)
    row = next((ln for ln in out.splitlines() if ln.startswith("t2 ")), "")
    check("a cell counts every attempt", "2/3" in row, row)
    row = next((ln for ln in out.splitlines() if ln.startswith("t4 ")), "")
    check("an error is left out of a cell's attempts and named", "2/2 1E" in row, row)
    line = next((ln for ln in out.splitlines() if ln.startswith("awl-1219")), "")
    check("the pass line counts all attempts, errors apart", "9/17 pass" in line and "1 timeouts" in line and "4 errors left out" in line, line)
    board = out.split("leaderboard does")[-1] if "leaderboard does" in out else ""
    awl = next((ln for ln in board.splitlines() if ln.startswith("awl ")), "")
    # TB 2.1: (1 + 2/3 + 0 + 1) / 4 = 66.7%; DeepSWE: (2/3 + 0) / 2 = 33.3%; macro 50.0%
    check("per-benchmark resolve rates and their macro average", "50.0%" in awl and "TB 2.1 66.7% (4 tasks)" in awl and "DeepSWE 33.3% (2 tasks)" in awl, awl)
    check("org/ is dropped from task names", "\nt1 " in out and "terminal-bench/" not in out, out[:200])
    check("a task whose attempts all errored is named, not scored", "not scored: t5" in board, board)
    mini = next((ln for ln in board.splitlines() if ln.startswith("mini-swe-agent ")), "")
    check("the second run name is compared with the first, paired, over the shared tasks",
          "vs awl:" in mini and "points" in mini and "over 6 shared tasks" in mini, mini)
    out2 = subprocess.run([sys.executable, os.path.join(HERE, "tb_report.py"), "--ref", "mini-swe-agent", *plan],
                          capture_output=True, text=True, env={**os.environ, "TB_RESULTS": tb}).stdout
    awl2 = next((ln for ln in out2.split("leaderboard does")[-1].splitlines() if ln.startswith("awl ")), "")
    check("--ref picks the run name to compare with", "vs mini-swe-agent:" in awl2, awl2)

    def run(*a):
        return subprocess.run([sys.executable, os.path.join(HERE, "tb_report.py"), *a], capture_output=True, text=True,
                              env={**os.environ, "TB_RESULTS": tb})
    trial(os.path.join(tb, "jobs", "pi-1201-000000"), "t1", 0, "next")
    p = run("pi-1101-000000", "pi-1201-000000", "--board")
    pi = next((ln for ln in p.stdout.split("leaderboard does")[-1].splitlines() if ln.startswith("pi ")), "")
    check("an unknown Terminal-Bench version is its own benchmark, not pooled with TB 2.0",
          "terminal-bench-2-2 100.0% (1 tasks)" in pi and "TB 2.0 75.0% (4 tasks)" in pi, pi)
    p = subprocess.run([sys.executable, os.path.join(HERE, "tb_report.py"), *plan], capture_output=True, text=True,
                       env={**os.environ, "TB_RESULTS": tb, "BOARD_K": "x"})
    check("a BOARD_K that is not a whole number is a message, not a crash", p.returncode == 1 and "BOARD_K" in p.stderr
          and "Traceback" not in p.stderr, p.stderr)
    p = run("--ref", "nobody", *plan)
    check("--ref with an unknown run name fails, naming the run names", p.returncode != 0 and "mini-swe-agent" in p.stderr, p.stderr)
    p = run("pi-1101-000000")
    check("an old TB 2.0 job is not split into benchmarks nor scored as the board",
          p.returncode == 0 and "leaderboard does" not in p.stdout and "3/4 pass" in p.stdout, p.stdout + p.stderr)
    p = run("pi-1101-000000", "--board")
    pi = next((ln for ln in p.stdout.split("leaderboard does")[-1].splitlines() if ln.startswith("pi ")), "")
    check("--board on it: TB 2.0 from the task path, the old result with the rest of its job",
          "TB 2.0 75.0% (4 tasks)" in pi and "TB 2.1" not in pi and "all 3" not in pi, pi)

with tempfile.TemporaryDirectory() as tb:
    for i, (t, m) in enumerate({"t1": "EnvironmentStartTimeoutError", "t2": "AgentSetupTimeoutError", "t3": "AgentTimeoutError",
                                "t4": "VerifierTimeoutError", "t5": "pass"}.items()):
        trial(os.path.join(tb, "jobs", "awl-1220-000000"), t, i, m)
    out = subprocess.run([sys.executable, os.path.join(HERE, "tb_report.py"), "awl-1220-000000"], capture_output=True, text=True,
                         env={**os.environ, "TB_RESULTS": tb}).stdout
    cell = {ln.split()[0]: ln.split()[1] for ln in out.splitlines() if ln[:1] == "t" and ln[1:2].isdigit()}
    check("a container or a setup that timed out is an error, not an attempt; the agent's own time limit is one",
          cell == {"t1": "E", "t2": "E", "t3": "T", "t4": "T", "t5": "pass"} and "1/3 pass" in out and "2 errors left out" in out, out)

# tb.sh against stubs: the run's name on each upstream, with a tag and without. No Docker, no Harbor, no model.
with tempfile.TemporaryDirectory() as w:
    os.makedirs(os.path.join(w, "arena", "harbor"))
    shutil.copy(os.path.join(HERE, "tb.sh"), os.path.join(w, "arena"))
    shutil.copy(os.path.join(HERE, "harbor", "gateway-net.yaml.in"), os.path.join(w, "arena", "harbor"))
    for f in ("awl-arena/openrouter.key", "omarchy/local-ai/gateway.key"):
        os.makedirs(os.path.dirname(os.path.join(w, "home/.local/state", f)))
        open(os.path.join(w, "home/.local/state", f), "w").write("k\n")
    stubs = {"docker": 'case "$1 $*" in ps*) echo x-gateway ;; "inspect "*IPAddress*) echo 10.0.0.2 ;; "inspect "*) echo net ;; esac',
             "harbor": 'echo "url=$OPENAI_BASE_URL $*"', "mise": "echo /none", "sleep": ":", "pgrep": "exit 1",
             "curl": """echo '{"data": [{"id": "m", "max_model_len": 1000}]}'"""}
    os.makedirs(os.path.join(w, "bin"))
    for name, body in stubs.items():
        open(os.path.join(w, "bin", name), "w").write(f"#!/bin/bash\n{body}\n")
        os.chmod(os.path.join(w, "bin", name), 0o755)

    def names(upstream, tag):
        """(job name without its time, run name in the proxy's URL) that tb.sh gives Harbor."""
        env = {k: v for k, v in os.environ.items() if not k.startswith("TB_")}
        env.update(HOME=os.path.join(w, "home"), PATH=os.path.join(w, "bin") + os.pathsep + os.environ["PATH"], TB_UPSTREAM=upstream,
                   **({"TB_TAG": tag} if tag else {}))
        p = subprocess.run(["bash", os.path.join(w, "arena", "tb.sh"), "pi"], capture_output=True, text=True, env=env)
        words = p.stdout.split()
        if "--job-name" not in words:
            return p.stdout + p.stderr
        return words[words.index("--job-name") + 1].rsplit("-", 2)[0], words[0].split("/run/")[-1].split("/")[0]

    for up, plain in (("local", "pi"), ("openrouter", "pi-or")):
        got = names(up, ""), names(up, "a"), names(up, "b")
        check(f"tb.sh on {up}: a tag is in the job's name and in the proxy log's",
              got == ((plain, plain), (f"{plain}-a", f"{plain}-a"), (f"{plain}-b", f"{plain}-b")), got)

sys.exit(1 if fails else 0)
