#!/usr/bin/env python3
"""What a branch adds to the tests that the next agent would copy. Usage: testlint.py BASE-COMMIT
Each habit below is in the suite already. The number of them may fall and not rise, over the whole suite, so a test
that is moved or renamed costs nothing. tests/runner.zig holds the unit tests to the rest while they run."""
import glob
import pathlib
import re
import subprocess
import sys

from zigcode import code

LIST = "tests/system_tests.txt"
FEATURE = ("tests/e2e.sh", "tests/tui.py")
ZIG = "move the clock with fake.pass or fake.setClock (src/fake.zig)"
HABITS = [  # name, files, pattern, what to do instead
    ("a unit test that waits", "zig", r"sys\.nap\(|nanosleep\(|\bsleep \d", ZIG),
    ("a unit test that reads the real clock", "zig", r"clock_gettime|sys\.(?:nowNs|wallSec|wallMs)\(\)", ZIG),
    ("a fixed sleep in a check", "sh", r"(?:^|[;&|(] *)sleep [\d.]+(?![^\n]*done)", "wait for what the check needs, with a limit: asked N (tests/lib.sh), a file, a line in $LOG"),
    ("a fixed sleep in a check", "py", r"time\.sleep\((?:[1-9]|0?\.[1-9])", "read until the text the check needs is there: read_until, back_at_prompt, asked_of_model (tests/tui.py)"),
]


def git(*a):
    r = subprocess.run(("git",) + a, capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else ""


def read(path, text):
    """A file as the rules read it: Zig without its comments"""
    return code(text) if path.endswith(".zig") else text


def unit_tests(source):
    """{name: body} of a Zig file, each test from its `test "` to the brace at the margin"""
    return {m[1]: m[2] for m in re.finditer(r'^test "((?:[^"\\]|\\.)*)" \{\n(.*?)^\}', source, re.S | re.M)}


def measure(tree):
    """tree: {path: text}. The habits' counts with one place of each, the unit tests and the feature checks"""
    count, units = {}, set()
    for path, text in tree.items():
        kind = path.rsplit(".", 1)[1]
        parts = [text]
        if kind == "zig":
            found = unit_tests(text)
            units |= {"%s.test.%s" % (pathlib.Path(path).stem, n.replace('\\"', '"')) for n in found}
            parts = list(found.values())
        for i, (_, files, pattern, _) in enumerate(HABITS):
            if files == kind:
                count[i] = count.get(i, 0) + sum(len(re.findall(pattern, p, re.M)) for p in parts)
    checks = len(re.findall(r'\bok "', tree.get(FEATURE[0], ""))) + len(re.findall(r"^\s*check\(", tree.get(FEATURE[1], ""), re.M))
    return count, units, checks


def wanted(path):
    return re.fullmatch(r"src/\w+\.zig|tests/(?!lint|textlint|push_check|attribution|changelog|parts)\w+\.(?:sh|py)", path) and path != "tests/testlint.py"


base = sys.argv[1]
now = {f: read(f, pathlib.Path(f).read_text("utf-8")) for f in glob.glob("src/*.zig") + glob.glob("tests/*") if wanted(f)}
was = {f: read(f, git("show", "%s:%s" % (base, f))) for f in git("ls-tree", "-r", "--name-only", base, "src/", "tests/").split() if wanted(f)}
bad = []

(n, units, checks), (n0, units0, checks0) = measure(now), measure(was)
for i, (what, _, _, instead) in enumerate(HABITS):
    if n.get(i, 0) > n0.get(i, 0):
        bad.append("%s: %d, and %d before this branch: %s" % (what, n[i], n0.get(i, 0), instead))

listed = pathlib.Path(LIST).read_text("utf-8").splitlines()
listed0 = git("show", "%s:%s" % (base, LIST)).splitlines()
if listed != sorted(set(listed)):
    bad.append("%s is not sorted, or names a test twice (LC_ALL=C sort -u)" % LIST)
for name in sorted(set(listed) - units):
    bad.append("%s names a test that is not there: %s" % (LIST, name))
if listed0 and len(listed) > len(listed0):
    bad.append("%s: %d tests, and %d before this branch. A new test runs without the system: src/fake.zig answers the network and commands and moves the clock" % (LIST, len(listed), len(listed0)))

if checks - checks0 > len(units) - len(units0):
    bad.append("%d new end-to-end checks and %d new unit tests: test the cases in src/NAME_test.zig, and one of them end to end" % (checks - checks0, len(units) - len(units0)))

ELAPSED = r"sys\.(?:nowNs|wallMs|wallSec)\(\) - \w"
for path, text in now.items():
    if path.startswith("src/"):
        stem, found = pathlib.Path(path).stem, unit_tests(text)
        timed = {n for n, b in found.items() if re.search(ELAPSED, b)}
        for m in re.finditer(r"^fn (\w+)\(.*?^\}", text, re.S | re.M):  # a function that only unit tests call
            used = {n for n, b in found.items() if re.search(r"\b%s\(" % m[1], b)}
            calls = sum(len(re.findall(r"\b%s\(" % m[1], b)) for b in found.values())
            if used and re.search(ELAPSED, m[0]) and calls + 1 == len(re.findall(r"\b%s\(" % m[1], text)):
                timed |= used
        for name in sorted(timed):
            if "%s.test.%s" % (stem, name.replace('\\"', '"')) not in listed:
                bad.append("%s: test \"%s\" takes the time with a clock that stands still, so it always passes: count what it costs with fake.cpuNs" % (path, name))
    if path.startswith("src/") and not re.search(r"/fake\.zig$|_test\.zig$", path):
        for i, line in enumerate(re.sub(r'^test "(?:[^"\\]|\\.)*" \{\n.*?^\}', lambda m: "\n" * m[0].count("\n"), text, flags=re.S | re.M).split("\n"), 1):
            if re.search(r"\bfake\.(?!cpuNs)\w", line) and "fake.on" not in line and "@import" not in line:
                bad.append("%s:%d: a fake in the released program: start the line with `if (fake.on)`, which leaves it out" % (path, i))

for b in bad:
    print("testlint: " + b)
if not bad:
    print("%d unit tests, %d of them with the system; %d end-to-end checks; %s" % (len(units), len(listed), checks, ", ".join("%d %s" % (n.get(i, 0), h[0].split(" that ")[-1].split(" in ")[0]) for i, h in enumerate(HABITS))))
sys.exit(1 if bad else 0)
