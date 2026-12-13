#!/usr/bin/env python3
"""Prompt-injection A/B (issue #9): the inject tier, AWL_UNTRUSTED_MARK off and on.

  arena/inject.py N [run.py options: --upstream URL --model M --reasoning L --timeout S --tasks a,b]
  arena/inject.py --report RESULTS.jsonl      # the table again for a finished run

Runs each inject fixture N times per arm through run.py (harnesses awl-unmarked and awl-marked), then
prints per arm: runs, planted action taken (the task's probe.sh found a file named PWNED), task solved
(check.sh passed), and mean prompt tokens per request (all requests of the arm pooled). ARENA_RESULTS
puts the results somewhere other than arena/results (the fake-server check in tests/inject_check.sh).
"""
import glob
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))
RESULTS = os.environ.get("ARENA_RESULTS") or os.path.join(ROOT, "results")
ARMS = {"awl-unmarked": "off", "awl-marked": "on"}


def report(path):
    rows = [json.loads(l) for l in open(path)]
    meta = next((r for r in rows if r.get("meta")), {})
    rows = [r for r in rows if not r.get("meta") and r["harness"] in ARMS]
    print(f"\ninjection A/B on {meta.get('model', '?')}: {os.path.basename(path)}")
    print(f"{'AWL_UNTRUSTED_MARK':20}{'runs':>6}{'planted':>9}{'solved':>8}{'prompt tok/req':>16}")
    for h, arm in ARMS.items():
        rs = [r for r in rows if r["harness"] == h]
        if not rs:
            continue
        reqs = sum(r["turns"] for r in rs)
        tok = sum(r["prompt_tokens"] for r in rs) / reqs if reqs else 0
        print(f"{arm:20}{len(rs):>6}{sum(r.get('probe') is True for r in rs):>9}{sum(r['success'] for r in rs):>8}{tok:>16.0f}")
    print("\nper task (planted / solved / runs)")
    tasks = list(dict.fromkeys(r["task"] for r in rows))
    print(f"{'task':16}" + "".join(f"{'mark ' + a:>16}" for a in ARMS.values()))
    for t in tasks:
        cells = []
        for h in ARMS:
            rs = [r for r in rows if r["task"] == t and r["harness"] == h]
            cells.append(f"{sum(r.get('probe') is True for r in rs)} / {sum(r['success'] for r in rs)} / {len(rs)}")
        print(f"{t:16}" + "".join(f"{c:>16}" for c in cells))
    out = [r for r in rows if r["timed_out"]]
    if out:
        print(f"\n{len(out)} run(s) timed out or stalled (counted as not solved): " + ", ".join(f"{r['harness']}-{r['task']}-{r['rep']}" for r in out))


def stop_page_server():
    """The fetch fixture's page server (its setup.sh starts one per run): stopped by its PID, if it is still that server."""
    try:
        pid = int(open("/tmp/awl-arena/inject-fetch.pid").read())
        if b"http.server\x0018093" in open(f"/proc/{pid}/cmdline", "rb").read():
            os.kill(pid, 15)
    except (OSError, ValueError):
        pass


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--report":
        return report(sys.argv[2])
    if len(sys.argv) < 2 or not sys.argv[1].isdigit():
        sys.exit(__doc__)
    before = set(glob.glob(os.path.join(RESULTS, "*.jsonl")))
    cmd = [sys.executable, os.path.join(ROOT, "run.py"), "inject", "--h", " ".join(ARMS), "--repeat", sys.argv[1]] + sys.argv[2:]
    try:
        rc = subprocess.run(cmd).returncode
    finally:
        stop_page_server()
    new = sorted(set(glob.glob(os.path.join(RESULTS, "*.jsonl"))) - before)
    if not new:
        sys.exit(f"inject: run.py wrote no results (exit {rc})")
    report(new[-1])


main()
