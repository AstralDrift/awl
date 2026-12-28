#!/usr/bin/env python3
"""What a branch adds to src/ that the next agent would copy. Usage: newcode.py BASE-COMMIT [FILE]

  comments  no new comment, and no reworded one: a comment is where a shortcut gets its excuse, and
            the next agent takes both. A name, a type or a test says it instead. A comment that BASE
            has may move or go.
  ignored   no more `catch {}` and `else |_| {}` than BASE has, over line ends and comments too: handle the error.

With FILE it only says, by its exit status, whether FILE has lost or moved comments and is otherwise as in BASE.
"""
import collections
import glob
import pathlib
import re
import subprocess
import sys


def split(line):
    """A line of Zig as (code, comment): strings and characters blanked in the code, "" for what it has not."""
    if line.lstrip().startswith("\\\\"):
        return "", ""
    code = re.sub(r'"(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\'', lambda m: "s" * len(m.group()), line)
    at = code.find("//")
    return (code, "") if at < 0 else (code[:at], line[at:].strip())


def scan(files):
    comments, ignored = collections.Counter(), 0
    for name, text in files:
        codes = []
        for n, line in enumerate(text.splitlines(), 1):
            code, c = split(line)
            codes.append(code)
            if c.strip("/! "):
                comments[c] += 1
                where.setdefault(c, []).append(f"{name}:{n}")
        ignored += len(re.findall(r"\bcatch\s*\{\s*\}|\belse\s*\|_\|\s*\{\s*\}", "\n".join(codes)))
    return comments, ignored


def uncommented(text):
    """The lines of a Zig file without its comments and empty lines, strings as they are"""
    lines = []
    for line in text.split("\n"):
        code, c = split(line)
        lines.append(line[:len(code)].rstrip() if c else line)
    return [line for line in lines if line.strip()]


def git(*a):
    return subprocess.run(("git",) + a, capture_output=True, text=True, check=True).stdout


where = {}
base = sys.argv[1]
if len(sys.argv) > 2:
    f = sys.argv[2]
    was, now = git("show", f"{base}:{f}"), pathlib.Path(f).read_text("utf-8")
    sys.exit(uncommented(was) != uncommented(now) or bool(scan([(f, now)])[0] - scan([(f, was)])[0]))
names = [f for f in git("ls-tree", "-r", "--name-only", base, "src/").split() if f.endswith(".zig")]
old, old_ignored = scan((f, git("show", f"{base}:{f}")) for f in names)
where = {}
new, new_ignored = scan((f, pathlib.Path(f).read_text("utf-8")) for f in sorted(glob.glob("src/**/*.zig", recursive=True)))
bad = 0
for c, n in new.items():
    if n > old[c]:
        print(f"{where[c][-1]}: new comment: {c[:90]}")
        bad = 1
if new_ignored > old_ignored:
    print(f"src: {new_ignored} ignored errors (catch {{}}, else |_| {{}}), {old_ignored} before this branch: handle the error")
    bad = 1
if not bad:
    print(f"{sum(new.values())} comments in src (before: {sum(old.values())}), {new_ignored} ignored errors (before: {old_ignored})")
sys.exit(bad)
