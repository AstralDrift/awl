#!/usr/bin/env python3
"""What the unit tests cost, and whether any depends on its order, the time zone or what ran before it.
Usage: test_report.py path/to/the/test/program [--all]     (zig build test-report makes the program and runs this)
Runs the unit tests that need no system (tests/system_tests.txt has the others; --all runs those once too, one at a
time) in their own order and in other orders, each time in another time zone and locale. In their own order each test
that reads the clock runs at every moment of tests/runner.zig: a leap day, the new year, both changes of the clocks, 2038."""
import concurrent.futures
import os
import subprocess
import sys

ZONES = ["UTC", "America/New_York", "Asia/Kolkata", "Pacific/Kiritimati"]
SLOW = 100  # ms: a unit test over this is named


def run(order, only="--unit"):
    env = {k: v for k, v in os.environ.items() if not k.startswith("AWL_")}
    env.update(TZ=ZONES[order % len(ZONES)], LC_ALL="C.UTF-8" if order % 2 else "tr_TR.UTF-8")
    r = subprocess.run([sys.argv[1], only] + ["--order=%d" % order] * (order > 0), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env)
    rows, said = {}, []
    for line in r.stderr.decode("utf-8", "replace").splitlines():
        w = line.split(" ", 4)
        if len(w) == 5 and w[0] in ("ok", "FAIL", "skip") and w[1] in ("unit", "dated", "system"):
            rows[w[4]] = (w[0], w[1], float(w[2]), float(w[3]))
        else:
            said.append(line)
    return r.returncode, rows, said


with concurrent.futures.ThreadPoolExecutor(min(len(ZONES), os.cpu_count() or 1)) as pool:
    runs = list(pool.map(run, range(len(ZONES))))
if "--all" in sys.argv:
    code, rows, said = run(0, "--system")
    runs[0] = (runs[0][0] or code, {**runs[0][1], **rows}, runs[0][2] + said)

bad = False
first = runs[0][1]
for i, (code, rows, said) in enumerate(runs):
    failed = [n for n, r in rows.items() if r[0] == "FAIL"]
    where = "in their own order" if i == 0 else "in order %d, TZ=%s" % (i, ZONES[i])
    if code:
        bad = True
        print("FAIL %s: %s" % (where, "; ".join(failed) or "stopped after %d tests" % len(rows)))
        print("\n".join("     " + x for x in said[:30]))
        if i and not all(first.get(n, ("",))[0] == "FAIL" for n in failed):
            print("     it passes in its own order: it needs something an earlier test left, or that one leaves too much")
        if i:
            print("     again: %s --unit --order=%d" % (sys.argv[1], i))
print("%-7s %6s %10s %10s   slowest" % ("level", "tests", "ms", "cpu ms"))
for level in ("unit", "dated", "system"):
    of = sorted(((r[2], n) for n, r in first.items() if r[1] == level), reverse=True)
    if of:
        print("%-7s %6d %10.0f %10.0f   %.0f ms %s" % (level, len(of), sum(x for x, _ in of), sum(r[3] for r in first.values() if r[1] == level), of[0][0], of[0][1]))
print("\nunit tests over %d ms (one that reads the clock runs %d times):" % (SLOW, 6))
for ms, name in sorted(((r[2], n) for n, r in first.items() if r[1] != "system" and r[2] > SLOW), reverse=True)[:15]:
    print("%7.0f ms  %s" % (ms, name))
print("\n%s: %d tests, %d orders and time zones" % ("TEST REPORT FAIL" if bad else "TEST REPORT PASS", len(first), len(runs)))
sys.exit(1 if bad else 0)
