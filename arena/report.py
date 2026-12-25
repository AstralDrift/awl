#!/usr/bin/env python3
"""Print the arena scoreboard for a results file (default: newest).

  arena/report.py [results.jsonl] [--accept]

--accept stores this run's per-harness medians as arena/baseline.json (t1/t2) or baseline-<tier>.json.
Medians use passing runs only (a timeout would otherwise dominate); pass is over all runs but
infra failures (a run that stalled or sent no model request: arena/stats.py), which are counted
apart. A metric more than 10% worse than the baseline is flagged only when the gap is also larger
than the run-to-run spread (median absolute deviation for medians, the minimum detectable effect
for the pass rate), so one slow run does not turn a cell red. Under the table: the frontier
score when two or more harnesses ran (arena/frontier.py), then each pass rate with its 95%
Wilson interval, and for every pair of harnesses, the tasks only one of them passed.
"""
import glob
import json
import os
import statistics
import sys

import stats
import frontier

ROOT = os.path.dirname(os.path.abspath(__file__))
files = [a for a in sys.argv[1:] if a.endswith(".jsonl")] or [max(glob.glob(os.path.join(ROOT, "results", "*.jsonl")))]
path = ", ".join(os.path.basename(f) for f in files)
rows, metas = [], []
for f in files:  # several files: their runs pooled, when they ran the same tier on the same model
    rs = [json.loads(l) for l in open(f)]
    metas += [r for r in rs if r.get("meta")]
    rows += [r for r in rs if not r.get("meta")]
meta = metas[0] if metas else {}
if len({(m.get("tier"), m.get("model"), m.get("recipe", "")) for m in metas}) > 1:
    sys.exit("report: these files ran different tiers or models; report them one at a time")
color = sys.stdout.isatty()
REL_K = 3
print("arena egress: host harnesses map github.com, raw.githubusercontent.com, huggingface.co, hf.co (and related hosts) to 127.0.0.1; a raw IP is not blocked")

# metric, label, format, lower-is-better
METRICS = [
    ("success", "pass", "{:.0%}", False),
    ("wall_s", "wall s", "{:.1f}", True),
    ("harness_s", "harness s", "{:.1f}", True),
    ("turns", "turns", "{:.0f}", True),
    ("prompt_tokens", "prompt tok", "{:.0f}", True),
    ("completion_tokens", "compl tok", "{:.0f}", True),
    ("first_prompt_bytes", "1st req B", "{:.0f}", True),
    ("peak_main_kb", "main MB", "{:.1f}", True),
    ("peak_tree_kb", "tree MB", "{:.1f}", True),
    ("cost", "cost $", "{:.4f}", True),
]


def scored(rs):
    """The runs that say something about the harness: all but infra failures."""
    return [r for r in rs if stats.failure_class(r) != "infra"] or rs


def summarize(rs):
    out, spread = {}, {}
    rs = scored(rs)
    ok = [r for r in rs if r["success"]] or rs
    for k, *_ in METRICS:
        vals = [float(r.get(k, 0) or 0) for r in (rs if k == "success" else ok)]
        out[k] = sum(vals) / len(vals) if k == "success" else statistics.median(vals)
        spread[k] = stats.mde(len(vals)) if k == "success" else stats.mad(vals)
    return out, spread


harnesses = list(dict.fromkeys(r["harness"] for r in rows))
summary, spread = {}, {}
for h in harnesses:
    summary[h], spread[h] = summarize([r for r in rows if r["harness"] == h])
tier = meta.get("tier", "t2")
hosted = meta.get("upstream", "").startswith("https")
if hosted:  # one baseline per hosted model, never mixed with the local Qwen numbers
    bpath = os.path.join(ROOT, f"baseline-{tier}-{meta.get('model', '?').split('/')[-1]}.json")
else:
    bpath = os.path.join(ROOT, "baseline.json" if tier in ("t1", "t2") else f"baseline-{tier}.json")
base = json.load(open(bpath)) if os.path.exists(bpath) else {}

print(f"\n{meta.get('tier', '?')} on {meta.get('model', '?')} — {os.path.basename(path)} (medians; pass = rate)")
hdr = f"{'harness':8}" + "".join(f"{lab:>12}" for _, lab, _, _ in METRICS)
print(hdr)
print("-" * len(hdr))
for h in harnesses:
    line = f"{h:8}"
    for k, _, fmt, lower in METRICS:
        v = summary[h][k]
        shown = v / 1024 if k.endswith("_kb") else v
        cell = fmt.format(shown)
        b = base.get(h, {}).get(k)
        flag = ""
        if b:
            worse = (v - b) / b if lower else (b - v) / b
            if worse > 0.10 and abs(v - b) > spread[h][k]:
                flag = "!"
        cell += flag
        if flag and color:
            cell = f"\x1b[31m{cell:>12}\x1b[0m"
            line += cell
        else:
            line += f"{cell:>12}"
    print(line)

if len(harnesses) > 1:
    frontier.print_scores(rows, meta)

print("\npass rate (95% Wilson interval; infra failures left out and counted apart)")
for h in harnesses:
    rs = [r for r in rows if r["harness"] == h]
    sc = scored(rs)
    k, n = sum(r["success"] for r in sc), len(sc)
    lo, hi = stats.wilson(k, n)
    infra = len(rs) - len(sc) if len(sc) < len(rs) else 0
    print(f"  {h:8} {k}/{n} = {k / n if n else 0:.0%}  ({lo:.0%} to {hi:.0%})" + (f"  infra {infra}" if infra else ""))
per_h = {}
for h in harnesses:  # a task counts only with at least REL_K scored runs; how many of them passed every one
    by = {}
    for r in scored([r for r in rows if r["harness"] == h]):
        by.setdefault(r["task"], []).append(bool(r["success"]))
    per_h[h] = [v for v in by.values() if len(v) >= REL_K]
if any(per_h.values()):
    print(f"\npassed every time (tasks with {REL_K} or more scored runs)")
    for h in harnesses:
        full = per_h[h]
        print(f"  {h:8} {sum(all(v) for v in full)}/{len(full)}  sometimes {sum(any(v) and not all(v) for v in full)}  never {sum(not any(v) for v in full)}")
    print()
n_min = min((len(scored([r for r in rows if r["harness"] == h])) for h in harnesses), default=0)
print(f"  with {n_min} runs per harness, gaps under {stats.mde(n_min):.0%} in pass rate are noise (5% test, 80% power)")

tasks = list(dict.fromkeys(r["task"] for r in rows))


def task_rate(h, t):
    rs = scored([r for r in rows if r["task"] == t and r["harness"] == h])
    return sum(r["success"] for r in rs) / len(rs) if rs else None


if len(harnesses) > 1:
    print("\npaired by task (a task counts for the harness that passed more of its runs)")
    for i, a in enumerate(harnesses):
        for b in harnesses[i + 1:]:
            pairs = [(task_rate(a, t), task_rate(b, t)) for t in tasks]
            pairs = [(x, y) for x, y in pairs if x is not None and y is not None]
            a_only = sum(x > y for x, y in pairs)
            b_only = sum(y > x for x, y in pairs)
            print(f"  {a} vs {b}: " + stats.verdict(a_only, b_only, a, b))

if len(harnesses) > 1:  # deepagents' harness comparison: tasks every harness passed, or every one failed, tell them nothing
    split = [t for t in tasks if len({task_rate(h, t) for h in harnesses} - {None}) > 1]
    if split and len(split) < len(tasks):
        print(f"\non the {len(split)} of {len(tasks)} tasks that split the harnesses")
        for h in harnesses:
            sc = scored([r for r in rows if r["harness"] == h and r["task"] in split])
            k, n = sum(r["success"] for r in sc), len(sc)
            print(f"  {h:8} {k}/{n} = {k / n if n else 0:.0%}")
        print("  (leaving out tasks all passed or all failed overstates the gaps; the full set above is the headline)")

# Efficiency against each task's expected count (arena/tasks/<id>/expected.json, written by
# arena/expected.py): pooled sum actual / sum expected over passing runs (deepagents' step_ratio),
# so the number reads the same whatever mix of short and long tasks a run had.
expected = {}
for t in tasks:
    ef = os.path.join(ROOT, "tasks", t, "expected.json")
    if os.path.exists(ef):
        expected[t] = json.load(open(ef))
if expected:
    print(f"\nagainst expected steps ({len(expected)} of {len(tasks)} tasks have expected.json; passing runs only; 1.00 = as expected)")
    for h in harnesses:
        ok = [r for r in rows if r["harness"] == h and r["success"] and r["task"] in expected]
        cells = []
        for key, label in (("turns", "turn ratio"), ("tool_calls", "call ratio")):
            exp = sum(expected[r["task"]].get(key, 0) for r in ok)
            if exp:
                cells.append(f"{label} {sum(r.get(key, 0) or 0 for r in ok) / exp:.2f}")
        print(f"  {h:8} " + ("  ".join(cells) if cells else "no passing runs"))

print("\nper task (passes / runs)")
w = max([8] + [len(h) + 2 for h in harnesses])
print(f"{'task':12}" + "".join(f"{h:>{w}}" for h in harnesses))
for t in tasks:
    cells = []
    for h in harnesses:
        rs = [r for r in rows if r["task"] == t and r["harness"] == h]
        cells.append(f"{sum(r['success'] for r in rs)}/{len(rs)}")
    print(f"{t:12}" + "".join(f"{c:>{w}}" for c in cells))
if any(r.get("cost") for r in rows):
    print(f"\ntotal cost ${sum(r.get('cost', 0) or 0 for r in rows):.3f}, rate-limit retries {sum(r.get('retries', 0) for r in rows)}")
    from collections import Counter
    print("providers per run:", dict(Counter(",".join(r.get("providers", [])) or "?" for r in rows)))
fails = [r for r in rows if not r["success"]]
if fails:
    print("\nfailures")
    for r in fails:
        print(f"  {r['harness']:5} {r['task']:12} rep {r['rep']}  {stats.failure_class(r):8} {r.get('why') or ('timeout' if r['timed_out'] else '?')}")
    from collections import Counter
    for h in harnesses:
        c = Counter(stats.failure_class(r) for r in fails if r["harness"] == h)
        if c:
            print(f"  {h}: " + ", ".join(f"{n} {k}" for k, n in c.most_common()))
if any(r.get("switch_to") or r.get("tools_after") is not None for r in rows):
    print("\nswitch (before / after the proxy swapped the model)")
    print(f"{'harness':8} {'pass':>8} {'tools':>14} {'prompt tok':>18} {'cache miss':>14} {'refused':>12}")
    for h in harnesses:
        rs = [r for r in rows if r["harness"] == h]
        if not rs:
            continue
        def med(k):
            vals = [float(r.get(k, 0) or 0) for r in rs]
            return statistics.median(vals) if vals else 0
        print(f"{h:8} {sum(r['success'] for r in rs)}/{len(rs):<5} "
              f"{med('tools_before'):.0f}/{med('tools_after'):.0f}     "
              f"{med('prompt_before'):.0f}/{med('prompt_after'):.0f}        "
              f"{med('cache_miss_before'):.0f}/{med('cache_miss_after'):.0f}     "
              f"{med('refused_before'):.0f}/{med('refused_after'):.0f}")

print("\nmain MB = harness process only; tree MB = harness + its children (tools, workers). ! = >10% worse than baseline and past the run-to-run spread.")

if "--accept" in sys.argv:
    base.update(summary)  # medians and pass rate only; the spread is recomputed from each run
    json.dump(base, open(bpath, "w"), indent=1)
    print(f"baseline updated: {', '.join(harnesses)}")
