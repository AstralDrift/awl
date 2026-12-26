#!/usr/bin/env python3
"""Do the tests notice a mistake? Plants one at a time in a file of src/ and runs the tests that should fail.
Usage: mutate.py src/FILE.zig [-n COUNT] [--seed N] [--line A-B] [--tests FILTER] [--also COMMAND]
  -n        how many of the possible mistakes to plant, picked by --seed (default 120; 0: every one)
  --tests   the -Dtest-filter (default: FILE.test. and FILE_test.test.)
  --also    a shell command run when the unit tests pass; {awl} in it is the mistaken awl, built in Debug
Prints the mistakes no test noticed, then the score: noticed / planted. A mistake that does not compile does not count.
Each worker has a copy of the tree in a scratch folder, so the checkout is not touched."""
import argparse
import concurrent.futures
import os
import queue
import random
import re
import shutil
import subprocess
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SWAPS = {"==": "!=", "!=": "==", "<": "<=", "<=": "<", ">": ">=", ">=": ">", "and": "or", "or": "and", "+": "-", "-": "+", "*": "/", "+=": "-=", "true": "false", "false": "true", "@min": "@max", "@max": "@min", "continue": "break"}
TOKEN = re.compile(r'"(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\'|//.*|@?[A-Za-z_]\w*|\d+|[-+*/=!<>|&]+|.')
CALL = re.compile(r"^\s*(?:try )?[a-z][\w.]*\([^{}]*\);$|^\s*[a-z][\w.*]* [-+]?= [^{}]*;$")


def mistakes(source):
    """(line, column, old, new) for each mistake that can be planted outside tests and comments"""
    out = []
    body = re.split(r'(?m)^test "', source, maxsplit=1)[0]
    for n, line in enumerate(body.split("\n")):
        text = line.strip()
        if not text or text.startswith(("//", "\\\\", "const ")) and "@import" in text:
            continue
        if text.startswith("\\\\"):
            out.append((n, line.index("\\\\") + 2, "", "X"))
            continue
        if CALL.match(line) and not text.startswith(("defer", "return")):
            out.append((n, len(line) - len(line.lstrip()), text, ""))
        prev = ""
        for m in TOKEN.finditer(line):
            w = m.group()
            if w.startswith("//"):
                break
            spaced = line[m.start() - 1:m.start()] == " " and line[m.end():m.end() + 1] == " "
            if w in SWAPS and (w[0] in "@tfc" or spaced):
                out.append((n, m.start(), w, SWAPS[w]))
            elif w == "!" and prev in "( ":
                out.append((n, m.start(), w, ""))
            elif w.isdigit() and prev not in ("[", "u", "i", ".") and "<<" not in line:  # a capacity one larger is no mistake
                out.append((n, m.start(), w, str(int(w) + 1)))
            elif len(w) > 3 and w[0] == '"' and prev not in ("@",) and "import" not in line:
                out.append((n, m.start() + 1, "", "X"))
            prev = w
    return out


def main():
    p = argparse.ArgumentParser()
    p.add_argument("file")
    p.add_argument("-n", type=int, default=120)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--line", default="")
    p.add_argument("--tests", action="append")
    p.add_argument("--also", default="")
    a = p.parse_args()
    name = os.path.basename(a.file)[:-4]
    lines = open(os.path.join(ROOT, a.file), encoding="utf-8").read().split("\n")
    every = mistakes("\n".join(lines))
    if a.line:
        lo, hi = map(int, a.line.split("-"))
        every = [m for m in every if lo <= m[0] + 1 <= hi]
    picked = sorted(random.Random(a.seed).sample(every, min(a.n or len(every), len(every))))
    filters = a.tests or [f + ".test." for f in (name, name + "_test") if os.path.exists(os.path.join(ROOT, "src", f + ".zig")) and "\ntest \"" in open(os.path.join(ROOT, "src", f + ".zig"), encoding="utf-8").read()]
    top = tempfile.mkdtemp(dir=os.path.dirname(ROOT), prefix=".awl-mutate-")
    trees = queue.Queue()
    workers = max(1, (os.cpu_count() or 2) - 1)
    for i in range(workers):
        tree = os.path.join(top, str(i))
        shutil.copytree(ROOT, tree, ignore=shutil.ignore_patterns(".git", ".zig-cache", "zig-out", "arena"))
        trees.put(tree)

    def sh(cmd, tree):
        try:
            r = subprocess.run(cmd, cwd=tree, capture_output=True, text=True, timeout=60)
            return r.returncode, r.stdout + r.stderr
        except subprocess.TimeoutExpired:
            return 1, "timeout"

    def plant(m):
        n, col, old, new = m
        tree = trees.get()
        try:
            path = os.path.join(tree, a.file)
            line = lines[n][:col] + new + lines[n][col + len(old):]
            with open(path, "w", encoding="utf-8") as f:
                f.write("\n".join(lines[:n] + [line] + lines[n + 1:]))
            code, said = sh(["zig", "build", "test", "-Dcommit=x"] + ["-Dtest-filter=" + f for f in filters], tree)
            if code and "compilation errors" in said:
                return m, "invalid"
            if code == 0 and a.also:
                code, said = sh(["zig", "build", "-Doptimize=Debug", "-Dcommit=x"], tree)
                if code:
                    return m, "invalid"
                code, _ = sh(["bash", "-c", a.also.replace("{awl}", os.path.join(tree, "zig-out/bin/awl"))], tree)
            return m, "noticed" if code else "missed"
        finally:
            trees.put(tree)

    try:
        clean = trees.get()
        code, said = sh(["zig", "build", "test", "-Dcommit=x"] + ["-Dtest-filter=" + f for f in filters], clean)
        trees.put(clean)
        if code:
            raise SystemExit("the tests fail before any mistake is planted:\n" + said[-2000:])
        with concurrent.futures.ThreadPoolExecutor(workers) as pool:
            got = []
            for (n, col, old, new), how in pool.map(plant, picked):
                got.append(how)
                if how == "missed":
                    print("missed  %s:%d: %s -> %s   %s" % (a.file, n + 1, old[:40] or "(nothing)", new or "(nothing)", lines[n].strip()[:110]), flush=True)
    finally:
        shutil.rmtree(top, ignore_errors=True)
    count = {k: got.count(k) for k in ("noticed", "missed", "invalid")}
    valid = count["noticed"] + count["missed"]
    print("%s: %d of %d mistakes noticed, %.0f%% (%d of the %d possible planted, %d did not compile)" % (a.file, count["noticed"], valid, 100 * count["noticed"] / max(valid, 1), len(picked), len(every), count["invalid"]))


if __name__ == "__main__":
    main()
