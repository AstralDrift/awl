#!/usr/bin/env python3
"""Offline checks for arena/frontier.py: python3 arena/test_frontier.py

Chess-play numbers are TinkerBench's public scoring.json, scored the same way
as tasks/chess-play/tests/tb_score.py (Apache-2.0). No model is run.
"""
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import frontier  # noqa: E402

fails = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else (": " + detail if detail else "")))
    fails += not cond


def near(x, y, tol=1e-5):
    return abs(x - y) <= tol


# --- chess-play scoring.json (TinkerBench, fetched 2026-12-19) ---
CHESS = {
    "decades": 3,
    "bottom": 0.0,
    "ceiling": 1.0,
    "cost_edge_usd": 233.0004,
    "remaining_area": 0.904839,
    "untrained": [
        {"model": "Qwen3.8-27B", "q": 0.4331, "usd_per_pass": 233.0004},
        {"model": "Qwen3.5-9B", "q": 0.3885, "usd_per_pass": 169.3523},
        {"model": "Qwen3.5-4B", "q": 0.3239, "usd_per_pass": 140.5946},
        {"model": "gpt-oss-120b", "q": 0.4563, "usd_per_pass": 55.1705},
        {"model": "Qwen3.6-35B-A3B", "q": 0.3649, "usd_per_pass": 83.848},
        {"model": "NVIDIA-Nemotron-3.5-Lightning-30B-A3B-BF16", "q": 0.3309, "usd_per_pass": 128.9734},
    ],
}
# Values from running that scoring.json through TinkerBench's tb_score.py s0().
CHESS_S0 = {
    (1.0, 233.0004 / 1000): 100.0,
    (0.5, 10.0): 14.669073634619778,
    (0.6, 20.0): 13.052493352680912,
    (0.5, 50.0): 1.7944028086721164,
    (0.3, 200.0): 0.0,
    (0.7, 10.0): 24.74347847309501,
    (0.8, 5.0): 38.65239116056792,
    (0.4563, 55.1705): 0.0,  # gpt-oss-120b against the untrained set, itself included
}

chess_rects = [
    (frontier.quality_credit(u["q"], CHESS["bottom"], CHESS["ceiling"]),
     frontier.cost_credit(u["usd_per_pass"], CHESS["cost_edge_usd"], CHESS["decades"]))
    for u in CHESS["untrained"]
]
chess_area = frontier.remaining_area(chess_rects)
check("chess-play remaining_area matches scoring.json",
      near(chess_area, CHESS["remaining_area"], 1e-5),
      f"got {chess_area:.6f}")

for (q, c), want in CHESS_S0.items():
    got = frontier.pareto_lift(q, c, chess_rects, CHESS["cost_edge_usd"], CHESS["decades"],
                               CHESS["bottom"], CHESS["ceiling"])
    check(f"chess-play s0 q={q} c={c:g} matches tb_score.py",
          near(got, want, 1e-6),
          f"got {got:.8f} want {want:.8f}")

# A result inside a baseline rectangle scores 0: same pass, more tokens.
edge = 10000.0
decades = 3.0
base = [(0.8, frontier.cost_credit(2000.0, edge, decades))]
inside = frontier.pareto_lift(0.8, 4000.0, base, edge, decades)
check("a result inside a baseline rectangle scores 0", inside == 0.0, f"got {inside}")
same = frontier.pareto_lift(0.8, 2000.0, base, edge, decades)
check("the baseline scored against itself is 0", same == 0.0, f"got {same}")

# Better on both axes scores most.
both = frontier.pareto_lift(0.95, 500.0, base, edge, decades)
better_q = frontier.pareto_lift(0.95, 2000.0, base, edge, decades)
better_c = frontier.pareto_lift(0.8, 500.0, base, edge, decades)
check("better on both axes scores more than quality alone", both > better_q, f"{both} vs {better_q}")
check("better on both axes scores more than cost alone", both > better_c, f"{both} vs {better_c}")
check("better on both axes scores most among these three", both > better_q and both > better_c)

# remaining_area under 5% refuses.
# One baseline at pass 1.0 and P = 0.96 covers 0.96 of the square.
sat_p = 0.96
sat_c = edge / (10 ** (sat_p * decades))
sat_rects = [(1.0, frontier.cost_credit(sat_c, edge, decades))]
sat_area = frontier.remaining_area(sat_rects)
check("constructed saturated remaining_area is under 5%", sat_area < 0.05, f"got {sat_area}")
refused = False
try:
    frontier.pareto_lift(1.0, sat_c / 2, sat_rects, edge, decades)
except ValueError as e:
    refused = "remaining_area" in str(e)
check("remaining_area under 5% refuses", refused)

# File scoring: two harnesses, failures count in the token median.
def row(h, task, ok, prompt, out, wall=1.0, why=""):
    return {"harness": h, "task": task, "rep": 0, "success": ok, "why": why,
            "timed_out": False, "turns": 3, "wall_s": wall,
            "prompt_tokens": prompt, "completion_tokens": out}


rows = []
# pi: 3/3 at ~3000 tokens. awl: 3/3 at ~1500 tokens. cheap: 2/3 at ~800 tokens.
for t in ("a", "b", "c"):
    rows.append(row("pi", t, True, 2500, 500, wall=4.0))
    rows.append(row("awl", t, True, 1200, 300, wall=3.0))
rows.append(row("cheap", "a", True, 600, 200, wall=2.0))
rows.append(row("cheap", "b", True, 600, 200, wall=2.0))
rows.append(row("cheap", "c", False, 600, 200, wall=9.0, why="timeout"))
meta = {"meta": True, "tier": "t1", "model": "test-model"}

res = frontier.score_rows(rows, meta)
check("file score includes every harness", set(res["scores"]) == {"pi", "awl", "cheap"})
check("awl, same passes and fewer tokens than pi, scores above 0", res["scores"]["awl"] > 0,
      f"got {res['scores'].get('awl')}")
check("awl scores at least as much as pi on this file",
      res["scores"]["awl"] >= res["scores"]["pi"],
      f"awl {res['scores']['awl']} pi {res['scores']['pi']}")
# cheap lost a pass: tokens still count the failed run (median of 800, 800, 800).
q, c = res["points"]["cheap"]
check("failed runs stay in the token median", near(c, 800.0, 0.1), f"median {c}")
check("cheap pass rate is 2/3", near(q, 2 / 3, 1e-9), f"pass {q}")

# --baseline scores only the named others against that harness.
res_b = frontier.score_rows(rows, meta, baselines=["pi"])
check("--baseline pi scores awl and cheap, not pi",
      set(res_b["scores"]) == {"awl", "cheap"} and "pi" not in res_b["scores"])

# remaining_area refuse: a perfect, ~1000x cheaper baseline covers the square.
# Scoring mid against cheap+dear uses edge = dear's cost, so cheap has P ~ 1.
sat_rows = (
    [row("dear", t, True, 10000, 0) for t in "abc"]
    + [row("cheap", t, True, 10, 0) for t in "abc"]
    + [row("mid", t, True, 100, 0) for t in "abc"]
)
sat = frontier.score_rows(sat_rows, meta)
check("a saturated file is refused", sat["refused"] is not None and not sat["scores"],
      str(sat))

# CLI and report.py line, on a temp results file.
fd, path = tempfile.mkstemp(suffix=".jsonl")
os.close(fd)
try:
    with open(path, "w") as f:
        f.write(json.dumps(meta) + "\n")
        for r in rows:
            f.write(json.dumps(r) + "\n")
    cli = subprocess.run([sys.executable, os.path.join(HERE, "frontier.py"), path],
                         capture_output=True, text=True)
    check("CLI scores a two-harness file", cli.returncode == 0 and "frontier score" in cli.stdout,
          cli.stdout + cli.stderr)
    check("CLI names awl", "awl" in cli.stdout)
    report = subprocess.run([sys.executable, os.path.join(HERE, "report.py"), path],
                            capture_output=True, text=True)
    check("report.py prints the frontier line under the table",
          report.returncode == 0 and "frontier score" in report.stdout,
          report.stdout[-400:] + report.stderr)
    # table still first: harness header before the frontier line
    hi = report.stdout.find("harness")
    fi = report.stdout.find("frontier score")
    check("the frontier line sits under the table", 0 <= hi < fi)
finally:
    os.remove(path)

# Saturated CLI refuses with a non-zero exit.
fd, path = tempfile.mkstemp(suffix=".jsonl")
os.close(fd)
try:
    with open(path, "w") as f:
        f.write(json.dumps(meta) + "\n")
        for r in sat_rows:
            f.write(json.dumps(r) + "\n")
    cli = subprocess.run([sys.executable, os.path.join(HERE, "frontier.py"), path],
                         capture_output=True, text=True)
    check("CLI refuses a saturated file", cli.returncode != 0 and "not scored" in (cli.stdout + cli.stderr),
          cli.stdout + cli.stderr)
finally:
    os.remove(path)

sys.exit(1 if fails else 0)
