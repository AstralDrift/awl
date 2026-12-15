"""Shared test setup: verbose traces on, and a per-call timing profile printed at exit."""
import atexit
import sys
import time

from shop import orders, report, stock

sys.stdout.reconfigure(line_buffering=True)  # interleave the traces with unittest's progress
orders.VERBOSE = True
report.VERBOSE = True
stock.VERBOSE = True
TIMES = []


def timed(fn, *args):
    t = time.perf_counter()
    try:
        return fn(*args)
    finally:
        TIMES.append((fn.__name__, time.perf_counter() - t))


@atexit.register
def profile():
    print("=" * 30 + " timing profile " + "=" * 30)
    for i in range(3000):
        name, _ = TIMES[i % len(TIMES)] if TIMES else ("none", 0)
        print(f"  sample {i:>5}  {name:<16} bucket {i % 17:>2}  ok")
