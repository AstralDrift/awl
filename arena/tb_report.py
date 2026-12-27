#!/usr/bin/env python3
"""Per-task table for Terminal-Bench jobs run by arena/tb.sh.

  arena/tb_report.py [JOB ...] [--board] [--ref NAME]   (BOARD_K: attempts per task for reliability, default 3)   default: every job under results/tb/jobs with >= 10 trials

Pass/fail per task (T = agent timeout, E = an error before the tests ran, - = the tests failed,
? = finished with neither a reward nor an error, U = unfinished: no whole result.json) with agent seconds and completion
tokens (exact when trials ran one at a time, as --dev does), the score, wall time, and
model requests/tokens from the proxy log (records inside the job's time window;
agents run one at a time, so windows do not overlap). With several jobs, a last table
pools the jobs of each run name (AGENT, or AGENT-RECIPE from sweep.sh): harnesses on
one model side by side, over all their rounds.

A trial that errored before Harbor's verifier ran (E) says nothing about the agent, so it is left
out of the pass rate and counted apart, as deepagents' Harbor runs do; so is U, while ? counts as not passed. Each pass rate
carries its 95% Wilson interval (arena/stats.py). The "attempted" line below it leaves nothing out: how every
trial folder ended, passes over all of them, and how many planned trials have no folder. The "trial egress" line
says what is on record about the hosts-file map (GitHub and Hugging Face at 127.0.0.1): "configured" is what tb.sh
set (results/tb/egress/JOB.jsonl), "verified" and "failed" are what was seen in each task container (egress.json in the
trial's folder) and, for terminus-2, on the host. A job with no record is "unknown".

Several attempts per task (harbor's -k, as arena/board.sh and sweep.sh run) are all counted: a cell
shows passes/attempts. When the jobs cover more than one benchmark (Terminal-Bench 2.1 and DeepSWE,
told apart by the task folder or dataset name Harbor wrote in each result.json), a last table scores each run
name the way Harness Hub's leaderboard does: the resolve rate per benchmark, their macro average with
a 95% bootstrap interval, reliability over BOARD_K attempts (default 3, as the board), and the paired bootstrap against the first
run name (--ref NAME picks another): "tied" when the interval of the difference covers 0.
"""
import argparse, json, os, sys
from collections import Counter
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import stats  # noqa: E402

TB = os.environ.get("TB_RESULTS") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "results/tb")  # TB_RESULTS: for tests
JOBS = os.path.join(TB, "jobs")


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


NAMED = {"terminal-bench-2-1": "TB 2.1", "deep-swe-1-1": "DeepSWE", "terminal-bench": "TB 2.0", "terminal-bench-2": "TB 2.0"}
FOLDERS = {"tb21": "TB 2.1", "deepswe": "DeepSWE", "tb2": "TB 2.0"}


def bench_of(r):
    """The benchmark of a trial, from its result.json: the dataset Harbor ran (source: the -p folder's
    name), else the folder under results/tb nearest the task (task_id.path), else the dataset's own name."""
    src = str(r.get("source") or "").lower().replace("_", "-").replace(".", "-").split("/")[-1]
    if src in NAMED:
        return NAMED[src]
    for part in reversed(str((r.get("task_id") or {}).get("path") or "").replace("\\", "/").split("/")):
        if part in FOLDERS:
            return FOLDERS[part]
    if "deep-swe" in src or "deepswe" in src:
        return "DeepSWE"
    return src or "TB"  # an unknown dataset (a newer version, say) under its own name, never pooled with another


# how a trial ended, for the "attempted" line, and its mark in a cell; the marks in UNSCORED are not in the score
MARK = {"passed": "pass", "failed": "-", "agent timeout": "T", "verifier timeout": "T", "other timeout": "T",
        "setup error": "E", "agent error": "E", "unknown error": "E", "no reward": "?", "unfinished": "U"}
UNSCORED = "EU"


def read(path):
    """The JSON object in a file; {} when there is none, or one cut off while it was written."""
    try:
        with open(path) as f:
            r = json.load(f)
    except (FileNotFoundError, ValueError):
        return {}
    return r if isinstance(r, dict) else {}


def egress_of(job):
    """(what tb.sh configured, what host-egress.sh saw on the host) from results/tb/egress/JOB.jsonl; None for no record."""
    conf = host = None
    try:
        with open(os.path.join(TB, "egress", os.path.basename(os.path.normpath(job)) + ".jsonl")) as f:
            for r in map(json.loads, f):
                if isinstance(r, dict) and "configured" in r:
                    conf = r
                else:
                    host = r
    except (OSError, ValueError):  # none, or cut off: what stands before the cut counts
        pass
    return conf, host


def classify(r):
    """How a trial ended (a key of MARK), from its result.json."""
    if not (r.get("started_at") and r.get("finished_at")):  # cut off before Harbor closed it
        return "unfinished"
    rewards = (r.get("verifier_result") or {}).get("rewards") or {}
    exc = (r.get("exception_info") or {}).get("exception_type", "")

    def began(phase):
        return bool((r.get(phase) or {}).get("started_at"))

    if (rewards.get("reward") or 0) >= 1:
        return "passed"
    # the agent's own time limit, or another one after the agent had started; a container or a setup that timed
    # out (EnvironmentStartTimeoutError, AgentSetupTimeoutError) never got to the agent, so it is an error
    if exc == "AgentTimeoutError":
        return "agent timeout"
    if "Timeout" in exc and began("agent_execution"):
        return "verifier timeout" if exc == "VerifierTimeoutError" else "other timeout"
    if rewards:
        return "failed"
    if not exc:
        return "no reward"
    if exc == "CancelledError" or began("verifier"):  # stopped from outside, or perhaps the verifier's own fault
        return "unknown error"
    if began("agent_execution"):
        return "agent error"
    return "setup error" if began("environment_setup") or began("agent_setup") else "unknown error"


def load(job):
    d = os.path.join(JOBS, job)
    trials, wins, bench, ends, seen = {}, {}, {}, Counter(), {}
    t0, t1 = 1e20, 0
    hin = hout = 0  # Harbor's own token counts (agents that report them)
    for t in os.listdir(d):
        f = os.path.join(d, t, "result.json")
        if not (os.path.isfile(f) or "__" in t and os.path.isdir(os.path.join(d, t))):  # the job's own files
            continue
        r = read(f)
        end = classify(r)
        ends[end] += 1
        seen[t] = read(os.path.join(d, t, "egress.json"))
        if end == "unfinished":  # Harbor writes result.json last, config.json first
            c = read(os.path.join(d, t, "config.json")).get("task") or {}
            r = {"task_name": r.get("task_name") or c.get("name") or os.path.basename(c.get("path") or ""),
                 "source": r.get("source") or c.get("source"), "task_id": r.get("task_id") or c}
        task = (r.get("task_name") or t.split("__")[0]).split("/")[-1]  # "org/name" from a task.toml: the name
        if end == "unfinished":
            trials.setdefault(task, []).append(MARK[end])
            wins.setdefault(task, []).append(None)
            if bench_of(r) != "TB":
                bench.setdefault(task, bench_of(r))
            continue
        bench[task] = bench_of(r)
        ae = r.get("agent_execution") or {}
        win = (ts(ae["started_at"]), ts(ae["finished_at"])) if ae.get("finished_at") else None
        trials.setdefault(task, []).append(MARK[end])
        wins.setdefault(task, []).append(win)
        ar = r.get("agent_result") or {}
        hin += ar.get("n_input_tokens") or 0
        hout += ar.get("n_output_tokens") or 0
        t0, t1 = min(t0, ts(r["started_at"])), max(t1, ts(r["finished_at"]))
    known = set(bench.values()) - {"TB"}
    if len(known) == 1:  # a job runs one dataset: results that do not say which are from the same one
        bench = {t: next(iter(known)) for t in trials}
    agent = job.rsplit("-", 2)[0]
    reqs = []
    p = os.path.join(TB, "proxy", agent + ".jsonl")
    if os.path.exists(p):
        reqs = [x for x in map(json.loads, open(p)) if t0 <= x["t0"] <= t1]
    pin = sum(x["prompt_tokens"] for x in reqs)
    pout = sum(x["completion_tokens"] for x in reqs)
    if not pin:  # proxy before 2026-10-23 lost usage of non-streamed replies
        pin, pout = hin, hout
    cells = {}  # per task: mark, agent seconds, completion tokens (trials one at a time: windows are exact)
    for task, ws in wins.items():
        marks = trials[task]
        if len(marks) > 1:  # several attempts: passes / attempts scored, then the unscored ones and the timeouts
            n = sum(m not in UNSCORED for m in marks)
            cells[task] = f"{marks.count('pass')}/{n}" + "".join(f" {marks.count(m)}{m}" for m in UNSCORED + "?T" if m in marks)
            continue
        win = ws[0]
        if not win:
            cells[task] = marks[0]
            continue
        out = sum(x["completion_tokens"] for x in reqs if win[0] <= x["t0"] <= win[1])
        cells[task] = f"{marks[0]} {win[1] - win[0]:.0f}s {out / 1e3:.1f}K"
    planned = read(os.path.join(d, "result.json")).get("n_total_trials")  # the job's own result.json
    return dict(job=job, agent=agent, trials=trials, bench=bench, cells=cells, secs=max(t1 - t0, 0), reqs=reqs, pin=pin, pout=pout,
                ends=ends, seen=seen, egress=egress_of(job), planned=planned if isinstance(planned, int) else None)


ap = argparse.ArgumentParser(description="Per-task table for Terminal-Bench jobs run by arena/tb.sh.")
ap.add_argument("jobs", nargs="*", help="job folders under results/tb/jobs (default: every job with >= 10 trials;"
                " a name starting with - goes after --)")
ap.add_argument("--board", action="store_true", help="print the leaderboard-style table even for one benchmark")
ap.add_argument("--ref", help="run name the others are compared with on the leaderboard-style table (default: the first)")
opt = ap.parse_args()
board, ref = opt.board, opt.ref
jobs = opt.jobs or sorted(j for j in os.listdir(JOBS)
                          if len([t for t in os.listdir(os.path.join(JOBS, j)) if "__" in t]) >= 10)
rs = [load(j) for j in jobs]
tasks = sorted({t for r in rs for t in r["trials"]})
w = max(map(len, tasks), default=0)
print(" " * w + "".join(f" {r['agent'][:16]:>16}" for r in rs))
for t in tasks:
    print(t.ljust(w) + "".join(f" {r['cells'].get(t, ''):>16}" for r in rs))
print()


def line(name, group):
    marks = [v for r in group for vs in r["trials"].values() for v in vs]
    n = sum(m not in UNSCORED for m in marks)
    lo, hi = stats.wilson(marks.count("pass"), n)
    err = f"  {marks.count('E')} errors left out" if "E" in marks else ""
    return (f"{name}{marks.count('pass')}/{n} pass ({lo:.0%} to {hi:.0%})  {marks.count('T')} timeouts{err}  "
            f"{sum(r['secs'] for r in group if r['trials']) / 60:.0f} min  "
            f"{sum(len(r['reqs']) for r in group)} requests  {sum(r['pin'] for r in group) / 1e6:.1f}M prompt  "
            f"{sum(r['pout'] for r in group) / 1e3:.0f}K completion")


def attempted(group):
    """Every trial folder by how it ended, passes over all of them, and the planned trials with no folder."""
    ends = sum((r["ends"] for r in group), Counter())
    n = ends.total()
    lo, hi = stats.wilson(ends["passed"], n)
    how = ", ".join(f"{ends[e]} {e}" + ("s" if ends[e] > 1 and e.endswith(("timeout", "error")) else "") for e in MARK if ends[e])
    out = f"  attempted {n}: {how or 'none'}; {ends['passed']}/{n} of all attempts passed ({lo:.0%} to {hi:.0%})"
    told = [r for r in group if r["planned"] is not None]
    if told:
        out += (f"; {sum(max(r['planned'] - r['ends'].total(), 0) for r in told)} missing of "
                f"{sum(r['planned'] for r in told)} planned")
    if len(told) < len(group):
        out += "; planned total unknown" + (f" for {len(group) - len(told)} of {len(group)} jobs" if len(group) > 1 else "")
    return out


def egress(r):
    conf, host = r["egress"]
    out = stats.egress(r["seen"].items(), "trials", "configured, not observed" if conf and conf["configured"] else "unknown")
    if host or (conf and conf.get("agent") == "terminus-2"):  # its own process, which no task container holds
        out += "; terminus-2 on the host: " + stats.egress([("harbor run", host)], "runs", "not observed")
    return out


for r in rs:
    print(line(f"{r['job']:<32} ", [r]))
    print(attempted([r]))
    print(f"  trial egress: {egress(r)}")
if any(egress(r) != "unknown" for r in rs):
    print(stats.EGRESS_NOTE)
agents = list(dict.fromkeys(r["agent"] for r in rs))
if opt.ref and opt.ref not in agents:
    sys.exit(f"tb_report: --ref {opt.ref} is not one of the run names: {', '.join(agents)}")
try:
    K = int(os.environ.get("BOARD_K") or 3)
    assert K > 0
except (ValueError, AssertionError):
    sys.exit("tb_report: BOARD_K is a whole number of attempts, 1 or more")
if len(rs) > len(agents) or len(agents) > 1:
    print()
    aw = max(map(len, agents))
    for a in agents:
        group = [r for r in rs if r["agent"] == a]
        print(line(f"{a:<{aw}}  {len(group)} jobs  ", group))
        print(attempted(group))

if len(agents) > 1:  # tasks every agent passed, or every one failed, tell the agents nothing apart
    def rate(a, t):
        m = [v for r in rs if r["agent"] == a and t in r["trials"] for v in r["trials"][t] if v not in UNSCORED]
        return m.count("pass") / len(m) if m else None

    split = [t for t in tasks if len({rate(a, t) for a in agents} - {None}) > 1]
    if split and len(split) < len(tasks):
        print(f"\non the {len(split)} of {len(tasks)} tasks that split the agents")
        for a in agents:
            m = [v for r in rs if r["agent"] == a for t in split if t in r["trials"] for v in r["trials"][t] if v not in UNSCORED]
            print(f"{a:<{aw}}  {m.count('pass')}/{len(m)} pass")
        print("(leaving out tasks all passed or all failed overstates the gaps; the full set above is the headline)")


def scored(a):  # {benchmark: {task: [1, 0, ...]}} for one run name, unscored attempts left out
    out = {}
    for r in rs:
        if r["agent"] != a:
            continue
        for t, marks in r["trials"].items():
            if t in r["bench"]:  # else only unfinished trials that do not say their benchmark
                out.setdefault(r["bench"][t], {}).setdefault(t, []).extend(1 if m == "pass" else 0 for m in marks if m not in UNSCORED)
    return out


benches = {a: scored(a) for a in agents}
if len({b for s in benches.values() for b in s}) > 1 or board:
    names = sorted({b for s in benches.values() for b in s})
    k = K
    print("\nscored as Harness Hub's leaderboard does (macro average of the benchmarks, 95% bootstrap interval;"
          " the board scores TB 2.1 on 87 tasks and DeepSWE on 108)")
    aw = max(map(len, agents))
    base = ref or agents[0]
    for a in agents:
        s = benches[a]
        lo, hi = stats.macro_ci(s)
        per = "  ".join(f"{b} {stats.macro({b: s[b]}):.1%} ({len([t for t in s[b] if s[b][t]])} tasks)" for b in names if b in s)
        got = f"  scores {sum(len(v) for b in s.values() for v in b.values())} of {sum(r['ends'].total() for r in rs if r['agent'] == a)} attempts"
        al, an, left = stats.reliability(s, k)
        rel = f"  all {k}: {al:.0%}, at least 1: {an:.0%}" if al is not None else f"  no task with {k} scored attempts"
        if left and al is not None:
            rel += f" ({left} tasks with fewer than {k} scored attempts left out)"
        cmp = ""
        if a != base:
            p = stats.paired_ci(s, benches[base])
            if p is None:
                cmp = f"  vs {base}: no tasks in common"
            else:
                d, dl, dh, n = p
                word = "tied" if dl <= 0 <= dh else ("ahead" if d > 0 else "behind")
                cmp = f"  vs {base}: {d * 100:+.1f} points ({dl * 100:+.1f} to {dh * 100:+.1f}) over {n} shared tasks, {word}"
        print(f"{a:<{aw}}  {stats.macro(s):.1%} ({lo:.1%} to {hi:.1%})  {per}{got}{rel}{cmp}")
        have = {t for b in s.values() for t, v in b.items() if v}
        lost = sorted({t for r in rs if r["agent"] == a for t in r["trials"]
                       if not (s[r["bench"][t]][t] if t in r["bench"] else t in have)})
        if lost:
            print(f"{'':<{aw}}  no attempt with a result to score, so not scored: {', '.join(lost)}")
elif ref:
    print(f"(--ref {ref} is used by the leaderboard-style table, which prints with --board or two benchmarks)")
