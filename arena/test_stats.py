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
check("verdict noise", "within noise" in stats.verdict(1, 3, "awl", "pi") and stats.verdict(1, 3, "awl", "pi").startswith("pi 3"))
check("verdict ahead", "ahead" in stats.verdict(9, 1, "awl", "pi"))
check("verdict even", stats.verdict(2, 2).startswith("even"))
sys.exit(1 if fails else 0)
