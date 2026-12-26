#!/usr/bin/env python3
"""What a branch does to the code of src/, its comments left out. A new or corrected comment is no matter
of lint: a reviewer reads whether it is clear and true.

  newcode.py BASE-COMMIT        no more ignored errors, `catch {}` and `else |_| {}`, than BASE has: the next
                                agent copies them. A comment in the empty block handles nothing.
  newcode.py BASE-COMMIT FILE   passes if FILE has the code that it has in BASE: only comments changed
"""
import glob
import pathlib
import re
import subprocess
import sys

from zigcode import code


def lines(text):
    return [line.rstrip() for line in code(text).split("\n") if line.strip()]


def ignored(texts):
    return sum(len(re.findall(r"\bcatch\s*\{\s*\}|\belse\s*\|_\|\s*\{\s*\}", code(text, strings=False))) for text in texts)


def git(*a):
    return subprocess.run(("git",) + a, capture_output=True, encoding="utf-8", check=True).stdout


base = sys.argv[1]
if len(sys.argv) > 2:
    f = sys.argv[2]
    sys.exit(lines(git("show", f"{base}:{f}")) != lines(pathlib.Path(f).read_text("utf-8")))
names = [f for f in git("ls-tree", "-r", "--name-only", base, "src/").split() if f.endswith(".zig")]
old = ignored(git("show", f"{base}:{f}") for f in names)
new = ignored(pathlib.Path(f).read_text("utf-8") for f in glob.glob("src/**/*.zig", recursive=True))
if new > old:
    print(f"src: {new} ignored errors (catch {{}}, else |_| {{}}), {old} before this branch: handle the error")
    sys.exit(1)
print(f"{new} ignored errors in src (before: {old})")
