#!/usr/bin/env python3
"""Fix the tasks that sometimes pass, before any tuning, and split them into a tuning and a held-out set.

  arena/flaky.py RESULTS... [--h awl] [--write]

Pools the runs of one harness (infra failures left out) over results files of one model. A task with at least MIN_RUNS
runs that passed some and failed some is flaky: only there can a change to the harness show in passes. They are
sorted by pass rate, then by a hash of the name, and dealt in turn to the two sets, so neither is the easier one and
nobody chose. --write adds them to tiers.txt as `flaky` and `flaky-held`: tune on the first, run the second once, for the
arm that won. It refuses when they are there already: a set picked again after tuning is no longer held out. The
tasks of t5 are never in either (arena/evolve.py holds them out already).
"""
import hashlib
import json
import os
import sys

import stats

ROOT = os.path.dirname(os.path.abspath(__file__))
MIN_RUNS = 3


def tiers(path):
    return {k.strip(): v.split() for k, _, v in (line.partition(":") for line in open(path)) if v.strip()}


def split(runs, never=()):
    """{always, never, few, flaky, flaky-held}: task names, from {task: [passed, ...]}."""
    out = {"always": [], "never": [], "few": [], "flaky": [], "flaky-held": []}
    some = []
    for t, marks in sorted(runs.items()):
        if len(marks) < MIN_RUNS:
            out["few"].append(t)
        elif all(marks) or not any(marks):
            out["always" if all(marks) else "never"].append(t)
        elif t not in never:
            some.append((sum(marks) / len(marks), hashlib.sha256(t.encode()).hexdigest(), t))
    for i, (_, _, t) in enumerate(sorted(some)):
        out["flaky-held" if i % 2 else "flaky"].append(t)
    return out


def main(argv, path=os.path.join(ROOT, "tiers.txt")):
    files = [a for a in argv if a.endswith(".jsonl")]
    h = argv[argv.index("--h") + 1] if "--h" in argv else "awl"
    if not files:
        sys.exit(__doc__)
    runs, models = {}, set()
    for f in files:
        for r in map(json.loads, open(f)):
            if r.get("meta"):
                models.add(r.get("model"))
            elif r["harness"] == h and stats.failure_class(r) != "infra":
                runs.setdefault(r["task"], []).append(bool(r["success"]))
    if len(models) > 1:
        sys.exit(f"flaky: these files are of different models: {', '.join(sorted(map(str, models)))}")
    have = tiers(path)
    out = split(runs, have.get("t5", ()))
    for t in sorted(runs):
        print(f"  {t:20} {sum(runs[t])}/{len(runs[t])}")
    for k, v in out.items():
        print(f"{k}: {' '.join(sorted(v)) or '-'}")
    if out["few"]:
        print(f"({MIN_RUNS} runs or more are needed: run the tasks under `few` again)")
    if "--write" in argv:
        if "flaky" in have or "flaky-held" in have:
            sys.exit("flaky: arena/tiers.txt has the sets already, and they stay as they are")
        if out["few"] or not out["flaky"] or not out["flaky-held"]:
            sys.exit("flaky: not written: every task needs its runs, and each set a task")
        with open(path, "a") as f:
            f.writelines(f"{k}: {' '.join(sorted(out[k]))}\n" for k in ("flaky", "flaky-held"))


if __name__ == "__main__":
    main(sys.argv[1:])
