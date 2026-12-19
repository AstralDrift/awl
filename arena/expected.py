#!/usr/bin/env python3
"""Write each task's expected step count from a finished arena run.

  arena/expected.py RESULTS.jsonl [--harness awl] [--write]

For every task, the median turns and tool calls of the harness's passing runs. Without --write it
prints them; with --write it stores arena/tasks/<id>/expected.json ({"turns": N, "tool_calls": M})
for tasks that have at least two passing runs, leaving existing files alone unless --force.
report.py then prints each harness's turn and call ratio against these counts. Check the numbers
by hand before committing them: they set what "as expected" means for every later run.
"""
import json
import os
import statistics
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
if not args or not args[0].endswith(".jsonl"):
    sys.exit(__doc__)
harness = args[args.index("--harness") + 1] if "--harness" in args else "awl"
rows = [json.loads(line) for line in open(args[0])]
rows = [r for r in rows if not r.get("meta") and r["harness"] == harness and r["success"]]
for t in sorted({r["task"] for r in rows}):
    rs = [r for r in rows if r["task"] == t]
    exp = {k: round(statistics.median(r.get(k, 0) or 0 for r in rs)) for k in ("turns", "tool_calls")}
    path = os.path.join(ROOT, "tasks", t, "expected.json")
    note = ""
    if "--write" in args:
        if len(rs) < 2:
            note = "  (one passing run: not written)"
        elif os.path.exists(path) and "--force" not in args:
            note = "  (expected.json exists: --force to replace)"
        elif os.path.isdir(os.path.dirname(path)):
            canary = open(os.path.join(ROOT, "canary.txt")).read().strip().rsplit(" ", 1)[-1]
            json.dump({**exp, "canary": canary}, open(path, "w"))
            open(path, "a").write("\n")
            note = "  written"
    print(f"{t:12} turns {exp['turns']:3}  tool_calls {exp['tool_calls']:3}  from {len(rs)} runs{note}")
