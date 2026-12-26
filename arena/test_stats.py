#!/usr/bin/env python3
"""Offline checks for arena/stats.py: python3 arena/test_stats.py"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import stats  # noqa: E402

fails = 0


def check(name, cond):
    global fails
    print(("ok   " if cond else "FAIL ") + name)
    fails += not cond


def near(x, y, tol=0.002):
    return abs(x - y) <= tol


lo, hi = stats.wilson(26, 40)  # the 2026-12-12 night: awl 26/40
check("wilson 26/40", near(lo, 0.4954) and near(hi, 0.7795))
check("wilson 0/10 starts at 0", stats.wilson(0, 10)[0] == 0 and near(stats.wilson(0, 10)[1], 0.2775))
check("wilson 10/10 ends at 1", stats.wilson(10, 10)[1] == 1 and near(stats.wilson(10, 10)[0], 0.7225))
check("wilson with no runs", stats.wilson(0, 0) == (0.0, 1.0))
check("mde 40 runs", near(stats.mde(40), 0.3132))
check("mde shrinks with runs", stats.mde(120) < stats.mde(40) < stats.mde(20))
check("sign test 0 vs 5", near(stats.sign_test(0, 5), 0.0625))
check("sign test 1 vs 9", near(stats.sign_test(9, 1), 0.0215))
check("sign test even", stats.sign_test(3, 3) == 1.0 and stats.sign_test(0, 0) == 1.0)
check("mad ignores one slow run", stats.mad([10, 11, 12, 13, 300]) == 1)
check("mad of nothing", stats.mad([]) == 0)
row = {"success": False, "why": "", "timed_out": False, "turns": 5}
check("class pass", stats.failure_class({"success": True}) is None)
check("class stalled", stats.failure_class({**row, "why": "stalled (no model request)", "timed_out": True}) == "infra")
check("class no request", stats.failure_class({**row, "turns": 0}) == "infra")
check("class runaway", stats.failure_class({**row, "why": "runaway: 9000 tokens in one reply", "timed_out": True}) == "runaway")
check("class timeout", stats.failure_class({**row, "why": "timeout", "timed_out": True}) == "timeout")
check("class check", stats.failure_class({**row, "why": "AssertionError"}) == "check")
check("scored leaves out infra failures alone, and is empty when all are",
      stats.scored([{**row, "turns": 0}, row, {"success": True}]) == [row, {"success": True}] and stats.scored([{**row, "turns": 0}]) == [])
check("verdict noise", "within noise" in stats.verdict(1, 3, "awl", "pi") and stats.verdict(1, 3, "awl", "pi").startswith("pi 3"))
check("verdict ahead", "ahead" in stats.verdict(9, 1, "awl", "pi"))
check("verdict even", stats.verdict(2, 2).startswith("even"))
# Harness Hub's scoring: macro average over benchmarks, bootstrap intervals, paired ties
b1 = {"tb": {"a": [1, 1, 1], "b": [0, 0, 0], "c": [1, 0, 1]}, "swe": {"x": [1, 1, 0], "y": [0, 0, 0]}}
check("macro: per-benchmark task means, then their mean", near(stats.macro(b1), ((1 + 0 + 2 / 3) / 3 + (2 / 3 + 0) / 2) / 2))
check("macro: one benchmark is its own mean", near(stats.macro({"tb": {"a": [1], "b": [0]}}), 0.5))
check("macro: empty", stats.macro({}) == 0.0)
lo, hi = stats.macro_ci(b1)
check("macro_ci holds the score", lo <= stats.macro(b1) <= hi and 0 <= lo < hi <= 1)
check("macro_ci is the same run to run (fixed seed)", stats.macro_ci(b1) == stats.macro_ci(b1))
same = stats.paired_ci(b1, b1)
check("paired_ci: a harness against itself is 0, 0, 0 over its 5 tasks", same == (0.0, 0.0, 0.0, 5))
check("paired_ci: no tasks in common is None", stats.paired_ci({"tb": {"a": [1]}}, {"swe": {"a": [1]}}) is None)
better = {bn: {t: [1, 1, 1] for t in ts} for bn, ts in b1.items()}
d, lo, hi, _ = stats.paired_ci(better, b1)
check("paired_ci: all solved against b1 is ahead (interval above 0)", d > 0 and lo > 0)
n = {"tb": {f"t{i}": [1, 0, 1] if i % 2 else [0, 1, 0] for i in range(40)}}
m = {"tb": {f"t{i}": [0, 1, 0] if i % 2 else [1, 0, 1] for i in range(40)}}
d, lo, hi, _ = stats.paired_ci(n, m)
check("paired_ci: two harnesses that trade tasks are tied (interval covers 0)", near(d, 0) and lo < 0 < hi)
d, lo, hi, nt = stats.paired_ci({"tb": {"a": [1], "z": [1]}}, {"tb": {"a": [0], "q": [1]}})
check("paired_ci: only tasks both scored count", near(d, 1.0) and nt == 1)
# the draws do not depend on dict or set order (they did through set iteration, which changes per process)
rev = {bn: dict(reversed(list(ts.items()))) for bn, ts in reversed(list(n.items()))}
check("paired_ci and macro_ci do not depend on the order tasks were listed in",
      stats.paired_ci(rev, m) == stats.paired_ci(n, m) and stats.macro_ci(rev) == stats.macro_ci(n))
check("reliability: all three and at least one", stats.reliability(b1) == ((1 / 3 + 0) / 2, (2 / 3 + 1 / 2) / 2, 0))
check("reliability: none with three attempts, one left out", stats.reliability({"tb": {"a": [1, 0]}}) == (None, None, 1))
check("reliability: the first k of more attempts", stats.reliability({"tb": {"a": [1, 1, 1, 0, 0, 0]}}) == (1.0, 1.0, 0))
check("reliability: another k", stats.reliability({"tb": {"a": [1, 0]}}, k=2) == (0.0, 1.0, 0))

sys.exit(1 if fails else 0)
