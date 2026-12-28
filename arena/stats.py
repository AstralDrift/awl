"""Small statistics for the arena reports: how far a pass rate can be trusted at this many runs.

  wilson(k, n)        95% Wilson score interval for k passes out of n runs
  mde(n)              the smallest pass-rate gap two arms of n runs each can tell apart
  sign_test(a, b)     exact two-sided p-value for a tasks only A passed vs b only B passed
  failure_class(row)  infra / runaway / timeout / check for a failed run.py row
  scored(rows)        the rows without the infra failures
  macro(bench)        Harness Hub's headline: per benchmark the mean over tasks of the share of
                      attempts passed, then the mean over benchmarks
  macro_ci(bench)     its 95% bootstrap interval (tasks resampled within each benchmark)
  paired_ci(a, b)     macro(a) - macro(b) over the tasks both scored, its 95% bootstrap interval and
                      the task count (None with none shared); tied when the interval covers 0, as
                      the leaderboard ranks them
  reliability(b, k)   share of tasks solved on all of their first k attempts, and on at least one,
                      and how many tasks had fewer than k and were left out
  egress(records, unit)  what the records of the hosts-file check say, in words

An infra failure says nothing about the harness under test (the run stalled before or without
a model request, or never reached the model), so the reports leave it out of the pass rate and
count it apart. Pure functions: arena/test_stats.py checks them against known values.
"""
import math
import random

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


def scored(rows):
    """The runs that say something about the harness: all but infra failures. Empty when every run was one."""
    return [r for r in rows if failure_class(r) != "infra"]


def verdict(a_only, b_only, a="A", b="B"):
    """Words for a paired comparison: who is ahead, or that it is within noise."""
    p = sign_test(a_only, b_only)
    if a_only == b_only:
        return f"even ({a_only} each way)"
    lead, lag = (a, b) if a_only > b_only else (b, a)
    hi, lo = max(a_only, b_only), min(a_only, b_only)
    word = "ahead" if p < 0.05 else "within noise"
    return f"{lead} {hi} vs {lag} {lo}: {word} (sign test p={p:.2f})"


# Harness Hub's leaderboard (huggingface.co/spaces/harness-hub/harness-leaderboard) scores a harness
# as the macro average of its benchmarks' resolve rates, with a 95% bootstrap interval, and calls two
# harnesses tied when the paired bootstrap interval of their difference covers 0. A `bench` here is
# {benchmark: {task: [1, 0, 1]}}: one 0 or 1 per scored attempt (errors left out by the caller).


def _task_rate(attempts):
    return sum(attempts) / len(attempts)


def macro(bench):
    """Mean over benchmarks of the mean over tasks of each task's share of attempts passed."""
    rates = []
    for tasks in bench.values():
        scored = [_task_rate(a) for a in tasks.values() if a]
        if scored:
            rates.append(sum(scored) / len(scored))
    return sum(rates) / len(rates) if rates else 0.0


def _resample(bench, rng):
    out = {}
    for b in sorted(bench):  # sorted: the same draws whatever order the folders were listed in
        tasks = bench[b]
        names = sorted(t for t, a in tasks.items() if a)
        out[b] = {i: tasks[rng.choice(names)] for i in range(len(names))} if names else {}
    return out


def macro_ci(bench, reps=2000, seed=0):
    """(low, high) 95% bootstrap interval of macro(bench): tasks drawn with replacement in each benchmark."""
    rng = random.Random(seed)
    vals = sorted(macro(_resample(bench, rng)) for _ in range(reps))
    return vals[int(0.025 * reps)], vals[int(0.975 * reps) - 1]


def paired_ci(a, b, reps=2000, seed=0):
    """(difference, low, high, tasks): macro(a) - macro(b) over the tasks both scored, with its 95% paired
    bootstrap interval (the same tasks drawn for both) and how many tasks that is. Tied when
    low <= 0 <= high. None when the two share no scored task."""
    common = {}
    for bn in sorted(set(a) & set(b)):  # sorted: set order changes from run to run (PYTHONHASHSEED)
        ts = sorted(t for t in a[bn] if a[bn][t] and b[bn].get(t))
        if ts:
            common[bn] = ts
    if not common:
        return None

    def pick(src, sel):
        return {bn: {i: src[bn][t] for i, t in enumerate(ts)} for bn, ts in sel.items()}

    diff = macro(pick(a, common)) - macro(pick(b, common))
    rng = random.Random(seed)
    vals = []
    for _ in range(reps):
        sel = {bn: [rng.choice(ts) for _ in ts] for bn, ts in common.items()}
        vals.append(macro(pick(a, sel)) - macro(pick(b, sel)))
    vals.sort()
    return diff, vals[int(0.025 * reps)], vals[int(0.975 * reps) - 1], sum(map(len, common.values()))


def reliability(bench, k=3):
    """(all, any, left_out): over tasks with at least k scored attempts (their first k), macro-averaged
    over benchmarks like macro(), the share solved on all k and on at least one, and how many tasks had
    fewer than k scored attempts and were left out. (None, None, left_out) when no task has k."""
    alls, anys, left = [], [], 0
    for tasks in bench.values():
        full = [a[:k] for a in tasks.values() if len(a) >= k]
        left += sum(1 for a in tasks.values() if 0 < len(a) < k)
        if full:
            alls.append(sum(all(a) for a in full) / len(full))
            anys.append(sum(any(a) for a in full) / len(full))
    if not alls:
        return None, None, left
    return sum(alls) / len(alls), sum(anys) / len(anys), left


def egress(records, unit, unseen="unknown"):
    """What the records of the hosts-file check say, in words, each state with its own count. records: (run, record)
    pairs; a record is {"mapped": [names], "not_mapped": [names]}, as arena/harbor/host-egress.sh and awl_agent.py
    write it. A run without one is `unseen`."""
    n, ok, bad = 0, 0, []
    for run, r in records:
        n += 1
        yes, no = (r.get("mapped"), r.get("not_mapped")) if isinstance(r, dict) else (None, None)
        if not (isinstance(yes, list) and isinstance(no, list)):
            continue
        if no:
            bad.append(f"{run}: {len(no)} of {len(no) + len(yes)} names not mapped")
        elif yes:
            ok += 1
    if not (ok or bad):
        return unseen
    left = n - ok - len(bad)
    return "; ".join([f"verified for {ok} of {n} {unit}"] * (ok > 0)
                     + [f"failed for {len(bad)} of {n} {unit} ({', '.join(sorted(bad))})"] * (len(bad) > 0)
                     + [f"{unseen} for {left} of {n} {unit}"] * (left > 0))


# goes with any answer but "unknown"
EGRESS_NOTE = "(the map: GitHub and Hugging Face hosts at 127.0.0.1 in /etc/hosts; a raw IP is not blocked)"
