#!/usr/bin/env python3
"""The repository Q&A tasks (tier qa, arena/tasks/qa-*): questions on pinned Python packages, scored without a judge.

  qa_tasks.py setup PACKAGE   in the workdir: the package's pinned source, committed, so a changed file shows
  qa_tasks.py check KEY       score ANSWER.json against KEY (exit 0: every point)
  qa_tasks.py solve KEY       write the right ANSWER.json (arena/verify_tasks.sh)

A field scores its value (case and surrounding blanks ignored) and its evidence: every place it names must exist, and one must be
within SLACK lines of a deciding one. A wrong value, a key that was not asked for and a changed file are errors: the
task passes with none, and the last line says what was missed. The source comes from PyPI by its SHA-256 and is kept in
~/.cache/awl-arena/qa, so only the first run needs the network. PyPI and not GitHub: harnesses run with GitHub blocked.
"""
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

FILES = "https://files.pythonhosted.org/packages/"
PACKAGES = {
    "click": ("96/d3/f04c7bfcf5c1862a2a5b845c6b2b360488cf47af55dfa79c98f6a6bf98b5/click-8.1.7.tar.gz", "ca9853ad459e787e2192211578cc907e7594e294c7ccc834310722b41b9ca6de"),
    "requests": ("63/70/2bf7780ad2d390a8d301ad0b550f1581eadbd9a20f896afe06353c2a2913/requests-2.32.3.tar.gz", "55365417734eb18255590a9ff9eb97e9e1da868d4ccd6402399eaf68af20a760"),
    "sqlparse": ("73/82/dfa23ec2cbed08a801deab02fe7c904bfb00765256b155941d789a338c68/sqlparse-0.5.1.tar.gz", "bb6b4df465655ef332548e24f08e205afc81b9ab86cb1c45657a7ff173a3a00e"),
    "tenacity": ("cd/94/91fccdb4b8110642462e653d5dcb27e7b674742ad68efd146367da7bdb10/tenacity-9.0.0.tar.gz", "807f37ca97d62aa361264d497b0e31e92b8027044942bfa756160d908320d73b"),
    "pluggy": ("96/2d/02d4312c973c6050a18b314a5ad0b3210edb65a906f868e31c111dede4a6/pluggy-1.5.0.tar.gz", "2cffa88e94fdc978c4c574f15f9e59b7f4201d439195c3715ca9e2486f1d0cf1"),
}
ANSWER = "ANSWER.json"
SLACK = 3
CACHES = {"__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache"}  # left by running the code, not edits
GIT = ["git", "-c", "user.name=arena", "-c", "user.email=arena@localhost", "-c", "commit.gpgsign=false"]


def source(package):
    path, want = PACKAGES[package]
    cache = os.path.join(os.path.expanduser("~/.cache/awl-arena/qa"), os.path.basename(path))
    if os.path.exists(cache):
        data = open(cache, "rb").read()
        if hashlib.sha256(data).hexdigest() == want:
            return data
    data = urllib.request.urlopen(FILES + path, timeout=60).read()
    if hashlib.sha256(data).hexdigest() != want:
        sys.exit(f"qa: {package}: the download is not the pinned file")
    os.makedirs(os.path.dirname(cache), exist_ok=True)
    tmp = f"{cache}.{os.getpid()}"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, cache)
    return data


def setup(package):
    with tarfile.open(fileobj=io.BytesIO(source(package))) as t:
        members = t.getmembers()
        for m in members:  # drop the archive's own top folder
            m.name = m.name.partition("/")[2]
        t.extractall(".", [m for m in members if m.name], filter="data")
    if os.path.exists(".gitkeep"):
        os.remove(".gitkeep")
    commit()


def commit():
    """Commit the source, and keep its id beside the workdir: a commit made during the run does not move it."""
    for cmd in (["init", "-q"], ["add", "-Af"], ["commit", "-qm", "source"]):
        subprocess.run(GIT + cmd, check=True)
    with open(os.getcwd() + ".commit", "w") as f:
        f.write(subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout)


def changed():
    """Files that differ from the source as set up, committed or ignored ones too (a fresh index sees them all)."""
    first = open(os.getcwd() + ".commit").read().strip()
    with tempfile.TemporaryDirectory() as d:
        env = dict(os.environ, GIT_INDEX_FILE=os.path.join(d, "index"))
        subprocess.run(GIT + ["add", "-Af"], check=True, env=env, capture_output=True)
        out = subprocess.run(["git", "diff", "--cached", "--name-only", "--no-renames", "-z", first], check=True, env=env, capture_output=True).stdout
    names = [os.fsdecode(n) for n in out.split(b"\0") if n]
    return [n for n in names if n != ANSWER and not CACHES & set(n.split("/"))]


def same(got, want):
    if isinstance(want, bool) or isinstance(got, bool):
        return got is want
    if isinstance(want, str):
        return isinstance(got, str) and got.strip().casefold() == want.casefold()
    if isinstance(want, list):
        return isinstance(got, list) and len(got) == len(want) and all(same(g, w) for g, w in zip(got, want))
    return isinstance(got, (int, float)) and got == want


def place(text):
    """(path, line) of "path:line" when that line exists in the workdir, else None."""
    path, _, line = str(text).rpartition(":")
    path = os.path.normpath(path)
    if not line.isdecimal() or os.path.isabs(path) or path.startswith("..") or not os.path.isfile(path):
        return None
    with open(path, errors="replace") as f:
        n = sum(1 for _ in f)
    return (path, int(line)) if 1 <= int(line) <= n else None


def score(answer, fields):
    """(points, of, errors): a point for each right value and one for its evidence."""
    points, errors = 0, []
    if not isinstance(answer, dict):
        return 0, 2 * len(fields), ["ANSWER.json is not an object"]
    for k, f in fields.items():
        a = answer.get(k)
        if not isinstance(a, dict) or "value" not in a:
            errors.append(f"{k}: no answer")
            continue
        if same(a["value"], f["value"]):
            points += 1
        else:
            errors.append(f"{k}: wrong value")
        at = a.get("at")
        places = [place(x) for x in at] if isinstance(at, list) else []
        if not places or None in places or len(places) > 2:
            errors.append(f"{k}: evidence that is not one or two real places")
        elif any(p == path and lo - SLACK <= n <= hi + SLACK for p, n in places for path, lo, hi in f["at"]):
            points += 1
        else:
            errors.append(f"{k}: evidence elsewhere")
    errors += [f"{k}: not asked for" for k in answer if k not in fields]
    return points, 2 * len(fields), errors


def check(key):
    fields = json.load(open(key))["fields"]
    try:
        with open(ANSWER) as f:
            answer = json.load(f)
    except (OSError, ValueError) as e:
        sys.exit(f"qa: 0/{2 * len(fields)}: no readable {ANSWER} ({type(e).__name__})")
    points, of, errors = score(answer, fields)
    errors += [f"changed {n}" for n in changed()]
    print(f"qa: {points}/{of}" + (": " + "; ".join(errors) if errors else ""))
    sys.exit(bool(errors))


def solve(key):
    fields = json.load(open(key))["fields"]
    out = {k: {"value": f["value"], "at": [f"{f['at'][0][0]}:{f['at'][0][1]}"]} for k, f in fields.items()}
    with open(ANSWER, "w") as f:
        json.dump(out, f)


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("setup", "check", "solve"):
        sys.exit(__doc__)
    {"setup": setup, "check": check, "solve": solve}[sys.argv[1]](sys.argv[2])
