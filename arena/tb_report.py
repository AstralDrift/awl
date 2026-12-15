#!/usr/bin/env python3
"""Per-task table for Terminal-Bench jobs run by arena/tb.sh.

  arena/tb_report.py [JOB ...]   default: every job under results/tb/jobs with >= 10 trials

Pass/fail per task (T = agent timeout, E = an error before the tests ran, - = the tests failed)
with agent seconds and completion
tokens (exact when trials ran one at a time, as --dev does), the score, wall time, and
model requests/tokens from the proxy log (records inside the job's time window;
agents run one at a time, so windows do not overlap). With several jobs, a last table
pools the jobs of each run name (AGENT, or AGENT-RECIPE from sweep.sh): harnesses on
one model side by side, over all their rounds.

A trial that errored before Harbor's verifier ran (E) says nothing about the agent, so it is left
out of the pass rate and counted apart, as deepagents' Harbor runs do; each pass rate carries its
95% Wilson interval (arena/stats.py).
"""
import json, os, sys
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import stats  # noqa: E402

TB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "results/tb")
JOBS = os.path.join(TB, "jobs")


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def load(job):
    d = os.path.join(JOBS, job)
    trials, wins = {}, {}
    t0, t1 = 1e20, 0
    hin = hout = 0  # Harbor's own token counts (agents that report them)
    for t in os.listdir(d):
        f = os.path.join(d, t, "result.json")
        if not os.path.isfile(f):
            continue
        r = json.load(open(f))
        if not (r.get("started_at") and r.get("finished_at")):  # a trial cut off before Harbor closed it
            continue
        task = r.get("task_name") or t.split("__")[0]
        rew = ((r.get("verifier_result") or {}).get("rewards") or {}).get("reward") or 0
        exc = (r.get("exception_info") or {}).get("exception_type", "")
        verified = bool((r.get("verifier_result") or {}).get("rewards"))
        mark = "pass" if rew >= 1 else ("T" if "Timeout" in exc else "E" if exc and not verified else "-")
        ae = r.get("agent_execution") or {}
        win = (ts(ae["started_at"]), ts(ae["finished_at"])) if ae.get("finished_at") else None
        trials[task] = mark
        wins[task] = win
        ar = r.get("agent_result") or {}
        hin += ar.get("n_input_tokens") or 0
        hout += ar.get("n_output_tokens") or 0
        t0, t1 = min(t0, ts(r["started_at"])), max(t1, ts(r["finished_at"]))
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
    for task, win in wins.items():
        if not win:
            cells[task] = trials[task]
            continue
        out = sum(x["completion_tokens"] for x in reqs if win[0] <= x["t0"] <= win[1])
        cells[task] = f"{trials[task]} {win[1] - win[0]:.0f}s {out / 1e3:.1f}K"
    return dict(job=job, agent=agent, trials=trials, cells=cells, secs=t1 - t0, reqs=reqs, pin=pin, pout=pout)


jobs = sys.argv[1:] or sorted(j for j in os.listdir(JOBS)
                              if len([t for t in os.listdir(os.path.join(JOBS, j)) if "__" in t]) >= 10)
rs = [load(j) for j in jobs]
tasks = sorted({t for r in rs for t in r["trials"]})
w = max(map(len, tasks), default=0)
print(" " * w + "".join(f" {r['agent'][:16]:>16}" for r in rs))
for t in tasks:
    print(t.ljust(w) + "".join(f" {r['cells'].get(t, ''):>16}" for r in rs))
print()


def line(name, group):
    marks = [v for r in group for v in r["trials"].values()]
    n = len(marks) - marks.count("E")
    lo, hi = stats.wilson(marks.count("pass"), n)
    err = f"  {marks.count('E')} errors left out" if "E" in marks else ""
    return (f"{name}{marks.count('pass')}/{n} pass ({lo:.0%} to {hi:.0%})  {marks.count('T')} timeouts{err}  "
            f"{sum(r['secs'] for r in group if r['trials']) / 60:.0f} min  "
            f"{sum(len(r['reqs']) for r in group)} requests  {sum(r['pin'] for r in group) / 1e6:.1f}M prompt  "
            f"{sum(r['pout'] for r in group) / 1e3:.0f}K completion")


for r in rs:
    print(line(f"{r['job']:<32} ", [r]))
agents = list(dict.fromkeys(r["agent"] for r in rs))
if len(rs) > len(agents) or len(agents) > 1:
    print()
    aw = max(map(len, agents))
    for a in agents:
        group = [r for r in rs if r["agent"] == a]
        print(line(f"{a:<{aw}}  {len(group)} jobs  ", group))

if len(agents) > 1:  # tasks every agent passed, or every one failed, tell the agents nothing apart
    def rate(a, t):
        m = [r["trials"][t] for r in rs if r["agent"] == a and t in r["trials"] and r["trials"][t] != "E"]
        return m.count("pass") / len(m) if m else None

    split = [t for t in tasks if len({rate(a, t) for a in agents} - {None}) > 1]
    if split and len(split) < len(tasks):
        print(f"\non the {len(split)} of {len(tasks)} tasks that split the agents")
        for a in agents:
            m = [r["trials"][t] for r in rs if r["agent"] == a for t in split if t in r["trials"] and r["trials"][t] != "E"]
            print(f"{a:<{aw}}  {m.count('pass')}/{len(m)} pass")
        print("(leaving out tasks all passed or all failed overstates the gaps; the full set above is the headline)")
