"""Small statistics for the arena reports: how far a pass rate can be trusted at this many runs.

  wilson(k, n)        95% Wilson score interval for k passes out of n runs
  mde(n)              the smallest pass-rate gap two arms of n runs each can tell apart
  sign_test(a, b)     exact two-sided p-value for a tasks only A passed vs b only B passed
  failure_class(row)  infra / runaway / timeout / check for a failed run.py row

An infra failure says nothing about the harness under test (the run stalled before or without
a model request, or never reached the model), so the reports leave it out of the pass rate and
count it apart. Pure functions: arena/test_stats.py checks them against known values.
"""
import math

Z95 = 1.959964  # two-sided 95%
Z80 = 0.841621  # one-sided, 80% power


def wilson(k, n, z=Z95):
    """(low, high) of the Wilson score interval; (0, 1) with no runs."""
    if n <= 0:
        return 0.0, 1.0
    p = k / n
    d = 1 + z * z / n
    c = p + z * z / (2 * n)
    h = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n))
    lo, hi = (c - h) / d, (c + h) / d
    return (0.0 if k == 0 else max(0.0, lo)), (1.0 if k == n else min(1.0, hi))


def mde(n, p=0.5):
    """Smallest gap in pass rate between two arms of n runs each that a 5% test finds 80% of the time.

    p is the pass rate the gap sits around; 0.5 is the worst case and the default.
    """
    if n <= 0:
        return 1.0
    return min(1.0, (Z95 + Z80) * math.sqrt(2 * p * (1 - p) / n))


def sign_test(a, b):
    """Exact two-sided sign test: a tasks only arm A passed, b tasks only arm B passed."""
    n = a + b
    if n == 0:
        return 1.0
    k = min(a, b)
    tail = sum(math.comb(n, i) for i in range(k + 1)) / 2**n
    return min(1.0, 2 * tail)


def mad(vals):
    """Median absolute deviation: the spread of a metric across runs, robust to one slow run."""
    if not vals:
        return 0.0
    s = sorted(vals)
    m = s[len(s) // 2] if len(s) % 2 else (s[len(s) // 2 - 1] + s[len(s) // 2]) / 2
    d = sorted(abs(v - m) for v in s)
    return d[len(d) // 2] if len(d) % 2 else (d[len(d) // 2 - 1] + d[len(d) // 2]) / 2


def failure_class(row):
    """Why a failed arena run failed, as one word. None for a pass."""
    if row.get("success"):
        return None
    why = row.get("why") or ""
    if why.startswith("stalled") or not row.get("turns"):
        return "infra"  # no model request, or stopped waiting for one: the harness never got going
    if why.startswith("runaway"):
        return "runaway"  # one endless reply until the time limit
    if row.get("timed_out"):
        return "timeout"
    return "check"  # the run ended and the task's check said no


def verdict(a_only, b_only, a="A", b="B"):
    """Words for a paired comparison: who is ahead, or that it is within noise."""
    p = sign_test(a_only, b_only)
    if a_only == b_only:
        return f"even ({a_only} each way)"
    lead, lag = (a, b) if a_only > b_only else (b, a)
    hi, lo = max(a_only, b_only), min(a_only, b_only)
    word = "ahead" if p < 0.05 else "within noise"
    return f"{lead} {hi} vs {lag} {lo}: {word} (sign test p={p:.2f})"
