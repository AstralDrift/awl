#!/usr/bin/env python3
"""Offline check for arena/tb_report.py on made-up Harbor jobs: python3 arena/test_tb_report.py

Two run names, three attempts per task over two benchmarks (TB 2.1 and DeepSWE folders), errors
and timeouts: every attempt counts (not only the last), errors stay out of the score, and the
leaderboard-style table gives the macro average and the paired comparison. Beside the score, the
"attempted" line accounts for every trial: unfinished, unscored and missing ones too.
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

with tempfile.TemporaryDirectory() as tb:
    START, END = "2026-12-26T00:00:00Z", "2026-12-26T00:01:00Z"
    ran = {"started_at": START, "finished_at": END}
    reward = {"verifier_result": {"rewards": {"reward": 1}}}

    def record(job, name, r):
        """A trial folder: r is its result.json, as an object or as raw text; None for none."""
        os.makedirs(os.path.join(tb, "jobs", job, name))
        if isinstance(r, dict):
            r = json.dumps({"task_name": name.split("__")[0], "source": "terminal-bench-2-1", **ran, **r})
        if r is not None:
            open(os.path.join(tb, "jobs", job, name, "result.json"), "w").write(r)

    def error(kind, *phases):
        return {"exception_info": {"exception_type": kind}, **{p: ran for p in phases}}

    def report(*a):
        """(the lines of the report, its cells by task, stderr)"""
        p = subprocess.run([sys.executable, os.path.join(HERE, "tb_report.py"), *a], capture_output=True, text=True,
                           env={**os.environ, "TB_RESULTS": tb})
        out = p.stdout.splitlines()
        return out, {ln.split()[0]: ln.split()[1:] for ln in out if ln[:1] == "t" and ln[1:2].isdigit()}, p.stderr

    def after(out, start):
        """The line that follows the first one with this start."""
        return next((b for a, b in zip(out, out[1:]) if a.startswith(start)), "")

    three = "awl-1226-000000"
    record(three, "t1__a", {"agent_execution": ran, **reward})
    record(three, "t2__a", error("AgentRuntimeError", "agent_execution"))
    record(three, "t3__a", {"finished_at": None})
    out, cell, err = report(three, "--board")
    line = after(out, three)
    check("a pass, an agent error and an unfinished trial: 1/3 of all attempts, each accounted for",
          "attempted 3: 1 passed, 1 agent error, 1 unfinished; 1/3 of all attempts passed" in line, line + err)
    check("with no result.json of the job the planned total is unknown", "planned total unknown" in line and "missing" not in line, line)
    board = next((ln for ln in out if ln.startswith("awl ")), "")
    check("the board's score names its denominator", "100.0%" in board and "scores 1 of 3 attempts" in board, board)
    check("an unfinished trial is in the table and named as not scored",
          cell.get("t3") == ["U"] and any("not scored: t2, t3" in ln for ln in out), out)

    cut = "awl-1226-000001"
    long = "t9-a-task-with-a-name-longer-than-thirty-two-letters"  # Harbor cuts the folder's name, not config.json's
    record(cut, "t1__a", {"agent_execution": ran, **reward})
    record(cut, "t2__a", '{"task_name": "t2", "sta')
    record(cut, "t3__a", None)
    record(cut, long[:32] + "__a", None)
    json.dump({"task": {"path": f"/r/tb21/{long}", "source": "tb21"}}, open(os.path.join(tb, "jobs", cut, long[:32] + "__a", "config.json"), "w"))
    json.dump({"n_total_trials": 6}, open(os.path.join(tb, "jobs", cut, "result.json"), "w"))
    out, cell, err = report(cut)
    line = after(out, cut)
    check("a result.json that is cut off or not there is an unfinished trial",
          "attempted 4: 1 passed, 3 unfinished; 1/4 " in line and [cell.get(t) for t in ("t2", "t3", long)] == [["U"]] * 3, "\n".join(out) + err)
    check("planned trials with no folder are missing", "2 missing of 6 planned" in line and "unknown" not in line, line)

    kinds = "awl-1226-000002"
    for i, r in enumerate((
            {"agent_execution": ran, **reward},
            error("SandboxBuildFailedError", "environment_setup"),
            error("AgentSetupTimeoutError", "environment_setup", "agent_setup"),
            error("AgentRuntimeError", "environment_setup", "agent_setup", "agent_execution"),
            error("DockerError"),
            error("CancelledError", "environment_setup", "agent_execution"),
            error("RewardFileNotFoundError", "agent_execution", "verifier"),
            error("VerifierTimeoutError", "agent_execution", "verifier"),
            error("AgentTimeoutError", "agent_execution"),
            {"agent_execution": ran})):  # finished, with neither a reward nor an error
        record(kinds, f"t{i}__a", r)
    out, cell, err = report(kinds)
    line = after(out, kinds)
    check("setup, agent and unknown errors, both timeouts and a trial with no reward are counted apart",
          "attempted 10: 1 passed, 1 agent timeout, 1 verifier timeout, 2 setup errors, 1 agent error, 3 unknown errors, 1 no reward; 1/10 " in line,
          line + err)
    score = next((ln for ln in out if ln.startswith(kinds)), "")
    check("a trial with neither a reward nor an error has its own mark and still counts as not passed", cell.get("t9", [""])[0] == "?" and " 1/4 pass" in score, score)
    out, cell, err = report(three, cut, kinds, "--board")
    line = after(out, "awl  3 jobs")
    check("the run name's line pools its jobs", "attempted 17: 3 passed" in line and "3/17 of all attempts" in line
          and "2 missing of 6 planned; planned total unknown for 2 of 3 jobs" in line, line + err)
    check("a task scored in one job is not named as unscored for another job's error",
          any(ln.endswith(f"not scored: t2, t3, t4, t5, t6, {long}") for ln in out), out)
    record("awl-1226-000003", "t4__a", None)
    out, cell, err = report(three, "awl-1226-000003")
    check("an unfinished trial that does not say its benchmark is not taken for a second one",
          cell.get("t4") == ["U"] and not any("leaderboard does" in ln for ln in out), "\n".join(out) + err)

# what is on record about each job's network map: tb.sh's own record, and what was seen in the containers and on the host
with tempfile.TemporaryDirectory() as tb:
    GOOD, BAD = {"mapped": ["github.com", "hf.co"], "not_mapped": []}, {"mapped": ["hf.co"], "not_mapped": ["github.com"]}

    def job(name, records, *lines):
        """One trial per record (an object, raw text, or None for no egress.json), and the lines of tb.sh's record."""
        for i, r in enumerate(records):
            trial(os.path.join(tb, "jobs", name), f"t{i}", 0, "pass")
            if r is not None:
                open(os.path.join(tb, "jobs", name, f"t{i}__0", "egress.json"), "w").write(r if isinstance(r, str) else json.dumps(r))
        if lines:
            os.makedirs(os.path.join(tb, "egress"), exist_ok=True)
            open(os.path.join(tb, "egress", name + ".jsonl"), "w").write("".join(x + "\n" for x in lines))
        return name

    def egress(*names):
        """The report's egress lines, one per job, and whether its note on the map is there."""
        p = subprocess.run([sys.executable, os.path.join(HERE, "tb_report.py"), *names], capture_output=True, text=True,
                           env={**os.environ, "TB_RESULTS": tb})
        return [ln.split("trial egress: ")[1] for ln in p.stdout.splitlines() if "trial egress: " in ln], "a raw IP is not blocked" in p.stdout, p.stdout + p.stderr

    def conf(agent):
        return json.dumps({"agent": agent, "configured": ["github.com", "hf.co"]})

    none = job("terminus-2-1227-000000", [None, None])
    lines, note, out = egress(none)
    check("a job with no record is unknown, and no restriction is claimed", lines == ["unknown"] and not note
          and not any(x in out for x in ("127.0.0.1", "verified", "github.com", "on the host")), out)
    good = job("awl-1227-000000", [GOOD] * 3, conf("awl"))
    lines, note, out = egress(good)
    check("a job whose trials all saw the map is verified, and a raw IP is named as not blocked",
          lines == ["verified for 3 of 3 trials"] and note, out)
    mixed = job("awl-1227-000001", [GOOD, BAD, None, "{}", '{"mapped": ["github', "[1]"], conf("awl"))
    lines, note, out = egress(mixed)
    check("trials of one job that differ are counted apart, and one whose check failed is named",
          lines == ["verified for 1 of 6 trials; failed for 1 of 6 trials (t1__0: 1 of 2 names not mapped); "
                    "configured, not observed for 4 of 6 trials"], out)
    check("a failed check leaves the trial's result as it was", "6/6 pass" in out, out)
    lines, note, out = egress(job("awl-1227-000002", [GOOD, None]))
    check("without tb.sh's record, a trial that saw nothing is unknown, not configured",
          lines == ["verified for 1 of 2 trials; unknown for 1 of 2 trials"], out)
    ran = [job(f"terminus-2-1227-00001{i}", [None], conf("terminus-2"), *more) for i, more in enumerate(
        ([], [json.dumps(GOOD)], [json.dumps(BAD)], ['{"mapped": ["gith']))]
    lines, note, out = egress(*ran)
    check("terminus-2: its container is configured, not observed; its host side is what was seen there", lines == [
        "configured, not observed; terminus-2 on the host: " + x for x in (
            "not observed", "verified for 1 of 1 runs", "failed for 1 of 1 runs (harbor run: 1 of 2 names not mapped)", "not observed")], out)
    lines, note, out = egress(job("terminus-2-1227-000020", [None], json.dumps(GOOD)))
    check("terminus-2: what was seen on the host is shown also when tb.sh left no record",
          lines == ["unknown; terminus-2 on the host: verified for 1 of 1 runs"] and note, out)
    path = os.path.join(tb, "jobs", ran[1])
    lines, note, out = egress(ran[1], ran[1] + "/", path, path + "/")
    check("a job named by its folder's path, or with a slash at the end, has the same record",
          len(lines) == 4 and set(lines) == {"configured, not observed; terminus-2 on the host: verified for 1 of 1 runs"}, out)
    lines, note, out = egress(none, good, mixed)
    check("jobs in different states each have their own line", len(lines) == 3 and lines[0] == "unknown"
          and lines[1] == "verified for 3 of 3 trials" and "failed for 1" in lines[2], out)

# tb.sh against stubs: the run's name on each upstream, with a tag and without. No Docker, no Harbor, no model.
with tempfile.TemporaryDirectory() as w:
    os.makedirs(os.path.join(w, "arena", "harbor"))
    shutil.copy(os.path.join(HERE, "tb.sh"), os.path.join(w, "arena"))
    shutil.copy(os.path.join(HERE, "harbor", "gateway-net.yaml.in"), os.path.join(w, "arena", "harbor"))
    for f in ("awl-arena/openrouter.key", "omarchy/local-ai/gateway.key"):
        os.makedirs(os.path.dirname(os.path.join(w, "home/.local/state", f)))
        open(os.path.join(w, "home/.local/state", f), "w").write("k\n")
    stubs = {"docker": 'case "$1 $*" in ps*) echo x-gateway ;; "inspect "*IPAddress*) echo 10.0.0.2 ;; "inspect "*) echo net ;; esac',
             "host-egress.sh": 'echo "url= EGRESS_RECORD=$EGRESS_RECORD $*"', "harbor": 'echo "url=$OPENAI_BASE_URL $*"', "mise": "echo /none", "sleep": ":", "pgrep": "exit 1",
             "curl": """echo '{"data": [{"id": "m", "max_model_len": 1000}]}'"""}
    os.makedirs(os.path.join(w, "bin"))
    for name, body in stubs.items():
        open(os.path.join(w, "bin", name), "w").write(f"#!/bin/bash\n{body}\n")
        os.chmod(os.path.join(w, "bin", name), 0o755)
    os.rename(os.path.join(w, "bin", "host-egress.sh"), os.path.join(w, "arena", "harbor", "host-egress.sh"))

    def start(upstream, tag, agent="pi"):
        env = {k: v for k, v in os.environ.items() if not k.startswith("TB_")}
        env.update(HOME=os.path.join(w, "home"), PATH=os.path.join(w, "bin") + os.pathsep + os.environ["PATH"], TB_UPSTREAM=upstream,
                   **({"TB_TAG": tag} if tag else {}))
        return subprocess.run(["bash", os.path.join(w, "arena", "tb.sh"), agent], capture_output=True, text=True, env=env)

    def names(upstream, tag):
        """(job name without its time, run name in the proxy's URL) that tb.sh gives Harbor."""
        p = start(upstream, tag)
        words = p.stdout.split()
        if "--job-name" not in words:
            return p.stdout + p.stderr
        return words[words.index("--job-name") + 1].rsplit("-", 2)[0], words[0].split("/run/")[-1].split("/")[0]

    for up, plain in (("local", "pi"), ("openrouter", "pi-or")):
        got = names(up, ""), names(up, "a"), names(up, "b")
        check(f"tb.sh on {up}: a tag is in the job's name and in the proxy log's",
              got == ((plain, plain), (f"{plain}-a", f"{plain}-a"), (f"{plain}-b", f"{plain}-b")), got)
    overlay = open(os.path.join(HERE, "harbor", "gateway-net.yaml.in")).read()
    for agent in ("pi", "terminus-2"):
        p = start("local", "egress", agent)
        words = p.stdout.split()
        path = os.path.join(w, "arena/results/tb/egress", words[words.index("--job-name") + 1] + ".jsonl") if "--job-name" in words else ""
        rec = json.load(open(path)) if os.path.isfile(path) else {}
        check(f"tb.sh {agent}: the hosts it configured are on record under the job's name", rec.get("agent") == agent and "github.com" in rec["configured"]
              and [f'      - "{h}:127.0.0.1"' for h in rec["configured"]] == [ln for ln in overlay.splitlines() if ln.endswith(':127.0.0.1"')], (rec, p.stdout + p.stderr))
        if agent == "terminus-2":
            check("tb.sh terminus-2: the host side's check goes into the same record", f"EGRESS_RECORD={path}" in words, p.stdout)
    shutil.rmtree(os.path.join(w, "arena/results/tb/egress"), ignore_errors=True)
    open(os.path.join(w, "arena/results/tb/egress"), "w").close()  # a file, so no record can be written
    p = start("local", "norecord")
    check("tb.sh runs the job when it cannot write that record", p.returncode == 0 and "--job-name" in p.stdout, p.stdout + p.stderr)

sys.exit(1 if fails else 0)
