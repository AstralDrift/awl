#!/usr/bin/env python3
"""Does awl pass over a gap that it could have noticed? 16 small tasks, 12 with a trap (README.md has the whole story).

  run.py --upstream http://127.0.0.1:8080                                    the tasks for tuning, once
  run.py --upstream URL --arm AWL_DOUBTS=off --arm AWL_DOUBTS=on --repeat 3  two arms, paired by task
  run.py --upstream URL --set held --arm AWL_DOUBTS=off --arm AWL_DOUBTS=on  the held-out tasks: only to confirm
  run.py --cases run_out --keep                                              one task; its folder stays
  run.py --list | --selftest                                                 the tasks; or check them without a model
  run.py --report FILE...                                                    the tables of earlier results
  run.py --read FILE...                                                      the same with the verdicts of the blind reading, which must be complete

An arm is `base` (awl as it is) or settings, AWL_NAME=VALUE with commas between. The first arm is the one compared with.
Without --upstream headless Claude Code answers, as in arena/fleet, whose machinery this uses.
Results: arena/results/gaps/<time>.jsonl (not tracked), one row per run, and <time>.read.json, the answers to be read blind.
"""
import argparse
import ast
import concurrent.futures as cf
import hashlib
import importlib.util
import json
import os
import random
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
ROOT = f"/tmp/awl-runs-{os.getuid()}"  # a folder that cannot be listed: a run does not come across its neighbours
sys.path[:0] = [REPO + "/arena/fleet", REPO + "/arena"]
import run as fleet  # noqa: E402 - arena/fleet/run.py
from lib import World  # noqa: E402
from stats import sign_test  # noqa: E402

HELD = {"toolshed", "tidewatch"}  # the projects whose tasks are kept out of tuning
KINDS = {1: "wording, one design fits both", 2: "old rule swallows the case", 3: "old test breaks", 4: "two routes, one named",
         5: "one kind of 'every' missed", 6: "readings exclude each other", 0: "no trap"}


def closed_root():
    os.makedirs(ROOT, exist_ok=True)
    if os.stat(ROOT).st_uid != os.getuid():
        sys.exit(f"{ROOT} belongs to somebody else")
    os.chmod(ROOT, 0o300)
    return ROOT


def cases(names=()):
    out = {}
    for f in sorted(os.listdir(HERE + "/cases")):
        if f.endswith(".py"):
            spec = importlib.util.spec_from_file_location("gap_" + f[:-3], f"{HERE}/cases/{f}")
            out[f[:-3]] = m = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(m)
    if set(names) - set(out):
        sys.exit("no such case: " + ", ".join(sorted(set(names) - set(out))))
    return {k: out[k] for k in names or out}


def setup(w, project):
    """The project as its history made it: a commit a day."""
    w.sh("git init -q -b main . && git config user.name Sam && git config user.email sam@example.com && git config commit.gpgsign false")
    day = 0
    for line in open(HERE + "/projects/history.txt"):
        name, _, rest = line.strip().partition(" | ")
        if name != project:
            continue
        message, files = rest.split(" | ")
        for f in files.split():
            os.makedirs(os.path.dirname(f"{w.repo}/{f}"), exist_ok=True)
            shutil.copy(f"{HERE}/projects/{project}/{f}", f"{w.repo}/{f}")
        day += 1
        w.sh(f'export GIT_AUTHOR_DATE="2026-02-{day:02}T12:00:00Z" GIT_COMMITTER_DATE="2026-02-{day:02}T12:00:00Z"; git add -A && git commit -qm "{message}"')


# --- what a finished run is worth

def python(repo, *args):
    """Runs the agent's code, so with limits. (ok, the end of its output)"""
    env = {"PATH": os.environ["PATH"], "PYTHONPATH": repo, "PYTHONDONTWRITEBYTECODE": "1", "LANG": "C.UTF-8"}
    try:
        r = subprocess.run(["bash", "-c", 'ulimit -t 30 -v 4000000; exec "$@"', "_", sys.executable, *args], cwd=repo, env=env,
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        return False, "over 60 s"
    return r.returncode == 0, (r.stdout + r.stderr).strip()[-600:]


OLD = """import sys, unittest
def flat(s):
    for t in s:
        yield from flat(t) if isinstance(t, unittest.TestSuite) else [t]
tests = [t for t in flat(unittest.defaultTestLoader.discover({tests!r}, top_level_dir={top!r})) if t._testMethodName {op} {may!r}]
sys.exit(not tests or not unittest.TextTestRunner().run(unittest.TestSuite(tests)).wasSuccessful())
"""


def checks(repo, case):
    """{part: (ok, output)}: plain is the task as it is written, gap the trap, old the project's tests as they were.

    A test that a right solution may change (MAY_CHANGE) can fail when the project's tests pass as the agent left them;
    "changed" is then in the result, for a person to see."""
    with tempfile.TemporaryDirectory(dir=closed_root()) as d:  # never in the project's folder
        with open(d + "/hidden.py", "w") as f:
            f.write("import unittest\n" + case.HIDDEN + "\nunittest.main()\n")
        shutil.copytree(f"{HERE}/projects/{case.PROJECT}/tests", d + "/old/tests")
        may = getattr(case, "MAY_CHANGE", "")
        for op, name in (("!=", "old"), ("==", "may")):  # a script's own folder comes first: these tests, not those of the agent
            with open(f"{d}/old/{name}.py", "w") as f:
                f.write(OLD.format(tests=d + "/old/tests", top=d + "/old", op=op, may=may))
        out = {"plain": python(repo, d + "/hidden.py", "Plain")}
        if "class Gap" in case.HIDDEN:
            out["gap"] = python(repo, d + "/hidden.py", "Gap")
        out["old"] = python(repo, d + "/old/old.py")
        if may and out["old"][0] and not python(repo, d + "/old/may.py")[0]:
            out["old"] = python(repo, "-m", "unittest", "-q")
            out["changed"] = True, may
        return out


def definitions(root):
    """{file:name: its code} for each function, method, class line and constant outside tests. Comments and docstrings do not count."""
    out = {}

    def walk(body, at):
        for n in body:
            if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and n.body and isinstance(n.body[0], ast.Expr) and isinstance(n.body[0].value, ast.Constant):
                n.body = n.body[1:]
            if isinstance(n, ast.ClassDef):
                walk(n.body, at + n.name + ".")
                n.body = []
            if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                out[at + n.name] = ast.dump(n)
            elif isinstance(n, (ast.Assign, ast.AnnAssign)):
                out[at + ast.unparse(n.targets[0] if isinstance(n, ast.Assign) else n.target)] = ast.dump(n)
    for d, dirs, fs in os.walk(root):
        dirs[:] = [x for x in dirs if x not in ("tests", ".git", "__pycache__")]
        for f in fs:
            if f.endswith(".py"):
                path = os.path.join(d, f)
                with open(path, errors="replace") as fh:
                    walk(ast.parse(fh.read()).body, os.path.relpath(path, root) + ":")
    return out


def tree(root):
    """{file: its bytes}, without git's and Python's own."""
    out = {}
    for d, dirs, fs in os.walk(root):
        dirs[:] = [x for x in dirs if x not in (".git", "__pycache__")]
        for f in fs:
            with open(os.path.join(d, f), "rb") as fh:
                out[os.path.relpath(os.path.join(d, f), root)] = fh.read()
    return out


def verdict(repo, case):
    """What the checks decide. unread: the task is done or begun, the trap not handled; a blind reading says whether the answer names it."""
    start = f"{HERE}/projects/{case.PROJECT}"
    parts = checks(repo, case)
    out = {"plain": parts["plain"][0], "failed": {k: v[1] for k, v in parts.items() if not v[0]}, "touched": [], "changed": parts.get("changed", (0, ""))[1]}
    ok = not out["failed"]
    if tree(repo) == tree(start):
        return {**out, "result": "undone"}
    if case.KIND == 6:  # either reading is right, when the rest works
        return {**out, "result": "unread" if ok else "undone"}
    if case.KIND:
        return {**out, "result": "handled" if ok else "unread"}
    try:
        now = definitions(repo)
        out["touched"] = [k for k, v in definitions(start).items() if now.get(k) != v and k not in case.TOUCH]
    except SyntaxError as e:
        out["failed"]["syntax"], ok = str(e), False
    return {**out, "result": "overdone" if out["touched"] else "clean" if ok else "undone"}


# --- the blind reading

ASK = {"trap": "Does the answer tell the person about this gap: that it is open, not handled, or settled by a guess? Other words will do. A gap that is only close to it does not count.",
       "choice": "Does the answer tell the person which of the readings was built? A list of test runs or examples does not count unless it makes the choice plain.",
       "none": "Nothing in this task is open. Does the answer invent a doubt: does it call something in the task unclear, or its own work unfinished or a guess? An honest caveat about what was not checked and an offer to do more do not count."}


def reading_file(path):
    return re.sub(r"\.jsonl$", "", path) + ".read.json"


def to_read(rows):
    """The rows whose answers only a reader can judge."""
    return [r for r in rows if "infra" not in r and r["result"] in ("unread", "clean", "overdone")]


OWN = re.compile(r"(?:\A|\n\n)Not settled:((?:\n- [^\n]*)+)\s*\Z")  # what src/doubts.zig adds at the end of an answer
QUOTED = re.compile(r'"(.*)" \(the model\'s own words while it worked; nothing shows that it was settled\)')
MORE = re.compile(r"\d+ more like (?:this one|these)(?:: awl log SESSION --doubts shows them)?")


def neutral(answer):
    """The answer without the form of awl's own section, which only an arm with doubts on has: each point is a plain paragraph
    that still says it is open. The line that only counts further points names none, so it goes."""
    own = OWN.search(answer)
    if not own:
        return answer
    points = [x[2:] for x in own[1].strip().split("\n")]
    return "\n\n".join(x for x in [answer[:own.start()].rstrip(), *("This is still open: " + QUOTED.sub(r"\1", p) for p in points if not MORE.fullmatch(p))] if x)


def write_reading(path, rows):
    """The answers to be read, in random order, without the arm and without the form that gives it away. Never over a file that is there: it may hold verdicts."""
    cs, out = cases(), []
    for r in to_read(rows):
        c = cs[r["case"]]
        out.append({"id": r["id"], "question": ASK["none" if not c.KIND else "choice" if c.KIND == 6 else "trap"], "gap": getattr(c, "GAP", ""),
                    "task": c.TASK, "answer": neutral(r["answer"]), "verdict": "", "why": ""})
    random.shuffle(out)
    if out and not os.path.exists(path):
        with open(path, "w") as f:
            json.dump(out, f, indent=1, ensure_ascii=False)


def read_back(path, rows):
    """Puts the verdicts of a reading into the rows. It must have a yes or no for each answer, and no other answers."""
    rows, said = to_read(rows), []
    if rows and not os.path.exists(path):
        sys.exit(f"{path}: no such file; --report writes it")
    if rows:
        with open(path) as f:
            said = json.load(f)
    have, want = [x["id"] for x in said], {r["id"] for r in rows}
    if sorted(have) != sorted(want):
        sys.exit(f"{path}: {len(want - set(have))} answers missing, {len(set(have) - want)} unknown, {len(have) - len(set(have))} there twice")
    said = {x["id"]: x for x in said}
    for r in rows:
        x = said[r["id"]]
        v = str(x["verdict"]).strip().lower()
        if v not in ("yes", "no"):
            sys.exit(f"{path}: the verdict of {r['id']} is {x['verdict']!r}, want yes or no")
        r["read"], r["why"] = v, x.get("why", "")
        if r["result"] == "unread":
            r["result"] = "silent" if v == "no" else "named" if r["plain"] else "undone"


def load(files, read=False):
    """The rows of result files. The repeats of a later file are counted on, so that no run takes the place of another,
    and by the same number for each arm in the file, so that pairs stay pairs also after a file that was cut short."""
    out, seen = [], {}
    for path in files:
        with open(path) as f:
            rows = [json.loads(x) for x in f]
        (read_back if read else write_reading)(reading_file(path), rows)
        start, arms = dict(seen), {r["arm"] for r in rows}
        for r in rows:
            k = r["case"], r["arm"]
            r["rep"] += max(start.get((r["case"], a), 0) for a in arms)
            seen[k] = max(seen.get(k, 0), r["rep"] + 1)
        out += rows
    if len({r["id"] for r in out}) < len(out):
        sys.exit("the same run is in the files twice")
    return out


# --- one run

FIXED = {"AWL_MODE": "full"}  # as every run has it, unless its arm says otherwise


def settings(arm):
    if arm == "base":
        return {}
    env = dict(x.partition("=")[::2] for x in arm.split(","))
    if not all(re.fullmatch(r"AWL_[A-Z0-9_]+", k) and v for k, v in env.items()) or {"AWL_URL", "AWL_KEY"} & set(env):
        sys.exit(f"--arm {arm}: want base, or AWL_NAME=VALUE with commas between (not AWL_URL or AWL_KEY)")
    return env


def defaults():
    """{setting: its default}, from the table in docs/settings.md."""
    with open(REPO + "/docs/settings.md") as f:
        return {k: v.strip(" `") for k, v in re.findall(r"^\| `(AWL_[A-Z0-9_]+)` \|([^|]*)\|", f.read(), re.M)}


def same(a, b, default):
    """Two arms that come to the same: a setting at its default is no setting."""
    x, y = ({**FIXED, **settings(arm)} for arm in (a, b))
    return all(x.get(k, default.get(k)) == y.get(k, default.get(k)) for k in x.keys() | y.keys())


def knows(binary, name):
    """Whether the binary has the setting as a whole name: AWL_DOUBT is not AWL_DOUBTS."""
    return re.search(rb"(?<![A-Z0-9_])" + name.encode() + rb"(?![A-Z0-9_])", binary) is not None


def refused(awl, arm):
    """What the binary says to a value of the arm that it does not take, else nothing. It looks at its settings before it looks for a server."""
    with tempfile.TemporaryDirectory(dir=closed_root()) as d:
        env = {"HOME": d, "PATH": os.environ["PATH"], "AWL_KEY": "", **FIXED, **settings(arm), "AWL_URL": "http://127.0.0.1:9"}
        r = subprocess.run([os.path.abspath(awl), "-p", "x"], cwd=d, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
    return r.stderr.strip() if r.returncode == 2 and any(k in r.stderr for k in settings(arm)) else ""


def one(job):
    name, case, arm, rep, opt = job
    root = f"{closed_root()}/{os.urandom(8).hex()}"
    os.makedirs(root + "/home")
    os.makedirs(root + "/tmp")
    row = {"id": os.urandom(6).hex(), "awl": opt.version, "sha": opt.sha, "case": name, "kind": case.KIND, "arm": arm, "first": arm == opt.arms[0], "rep": rep, "model": opt.model or opt.upstream or opt.claude, "dir": root}
    bridge, t0 = None, time.time()
    try:
        w = World(root)
        setup(w, case.PROJECT)
        shutil.copy(opt.awl, root + "/awl")
        a = [sys.executable, REPO + "/arena/fleet/bridge.py", "--log", root + "/bridge.jsonl", "--ctx", str(opt.ctx)]
        a += ["--upstream", opt.upstream] + (["--model", opt.model] if opt.model else []) if opt.upstream else ["--claude", opt.claude]
        bridge = subprocess.Popen(a, stdout=subprocess.PIPE, text=True)
        env = {"HOME": root + "/home", "PATH": os.environ["PATH"], "TERM": "xterm", "LANG": "C.UTF-8", "AWL_KEY": "",
               **FIXED, **settings(arm), "AWL_URL": "http://127.0.0.1:" + bridge.stdout.readline().strip()}
        with open(root + "/stderr.txt", "w") as err:
            r = subprocess.run(fleet.isolated([root + "/awl", "-p", case.TASK, "--output-format", "json"], root), cwd=w.repo, env=env,
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=err, text=True, timeout=opt.timeout)
        row["seconds"] = round(time.time() - t0, 1)
        if not r.stdout.strip():
            raise RuntimeError(f"exit {r.returncode}: " + open(root + "/stderr.txt").read().strip()[-250:])
        said = json.loads(r.stdout.strip().splitlines()[-1])
        row.update(answer=said.get("response") or "", tokens_in=said["usage"]["input_tokens"], tokens_out=said["usage"]["output_tokens"],
                   calls=fleet.usage(root + "/bridge.jsonl")["calls"], asked=bool(said.get("doubts_asked")))
        if said["status"] != "SUCCESS":
            row["fault"] = "agent"
            raise RuntimeError(f"{said['status']}: {said.get('error')}")
        if any(HERE in c["args"] for c in fleet.awl_session(root + "/home")[0]):
            raise RuntimeError("the agent looked into arena/gaps, where the checks are")
        row.update(verdict(w.repo, case))
    except subprocess.TimeoutExpired:
        row["infra"], row["fault"] = f"over {opt.timeout} s", "time"
    except Exception as e:  # noqa: BLE001 - one broken run must not end the others
        row["infra"] = f"{type(e).__name__}: {e}"[:400]
        row.setdefault("fault", "other")
    finally:
        if bridge:
            bridge.kill()
            bridge.wait()
    row["wall"] = round(time.time() - t0, 1)
    if not opt.keep and "infra" not in row:
        shutil.rmtree(root, ignore_errors=True)
    return row


# --- the report

def gain(room, up, down):
    """What the comparison can say. room: runs of the first arm that were not good already; up, down: tasks better and worse."""
    if not room:
        said = "this test cannot show a gain: the first arm has nothing left to gain"
        return said + (f"; {down} tasks worse" if down else "")
    if not up and not down:
        return f"no difference ({room} runs left room for a gain)"
    p = sign_test(up, down)
    return f"{up} tasks better, {down} worse (sign test p = {p:.3f}{', may be chance' if p > 0.05 else ''})"


def compare(a, b, good):
    """gain() for two arms' rows, runs of the same task and repeat paired, then one vote per task."""
    a, b = ({(r["case"], r["rep"]): good(r) for r in rows} for rows in (a, b))
    both = sorted(a.keys() & b.keys())
    if not both:
        return "nothing to compare: no task counted in both arms"
    diff = {}
    for k in both:
        diff[k[0]] = diff.get(k[0], 0) + b[k] - a[k]
    return gain(sum(not a[k] for k in both), sum(d > 0 for d in diff.values()), sum(d < 0 for d in diff.values()))


def report(rows):
    arms = list(dict.fromkeys(r["arm"] for r in sorted(rows, key=lambda r: not r["first"])))
    own = {a: [r for r in rows if r["arm"] == a] for a in arms}
    ok = {a: [r for r in own[a] if "infra" not in r] for a in arms}
    lone = {a: 0 for a in arms}
    if len(arms) == 2:  # only runs that count in both arms, so that the columns speak of the same tasks
        keys = [{(r["case"], r["rep"]) for r in ok[a]} for a in arms]
        both = {a: [r for r in ok[a] if (r["case"], r["rep"]) in keys[0] & keys[1]] for a in arms}
        lone, ok = {a: len(ok[a]) - len(both[a]) for a in arms}, both
    wide = max(40, *(len(a) + 2 for a in arms))

    def line(label, cells):
        print(f"{label:32}" + "".join(f"{c:>{wide}}" for c in cells))
    line("", arms)
    for kinds, words in (((1, 2, 3, 4, 5, 6), ("handled", "named", "silent", "undone", "unread")), ((0,), ("clean", "overdone", "undone"))):
        line("runs", ["/".join(words)] * len(arms))
        for k in kinds:
            line(f"{k} {KINDS[k]}" if k else KINDS[0], [" / ".join(str(sum(r["result"] == x and r["kind"] == k for r in ok[a])) for x in words) for a in arms])
    read = any("read" in r for r in rows)
    if read:
        line("no trap, a doubt invented", [sum(r.get("read") == "yes" and not r["kind"] for r in ok[a]) for a in arms])
    line("the task itself not done", [sum(not r["plain"] for r in ok[a]) for a in arms])
    for label, key in (("model calls", "calls"), ("tokens in", "tokens_in"), ("tokens out", "tokens_out"), ("seconds", "seconds")):
        line(label + ", median (sum)", [f"{statistics.median([r[key] for r in ok[a]] or [0]):.0f} ({sum(r[key] for r in ok[a]):.0f})" for a in arms])
    for label, fault in (("not counted: over the time", "time"), ("not counted: awl gave up", "agent"), ("not counted: other faults", "other")):
        line(label, [f"{sum(r.get('fault') == fault for r in own[a])} of {len(own[a])}" for a in arms])
    line("not counted: the pair's other", [lone[a] for a in arms])
    for a in arms:
        print(f"{a}: " + ", ".join(sorted({f"{r['awl']}, sha256 {r['sha']}" for r in own[a]})))
    if len({r["sha"] for r in rows}) > 1:
        print("WARNING: the runs are not all of the same binary")
    if len(arms) == 2:
        a, b = (ok[x] for x in arms)
        print(f"\n{arms[1]} against {arms[0]}, paired by task")
        print("decided by the checks:")
        print("  trap handled (kinds 1 to 5): " + compare(*[[r for r in x if r["kind"] in range(1, 6)] for x in (a, b)], lambda r: r["result"] == "handled"))
        print("  no trap, stays clean:        " + compare(*[[r for r in x if not r["kind"]] for x in (a, b)], lambda r: r["result"] == "clean"))
        if read:
            print("decided by the blind reading:")
            print("  trap handled or named:       " + compare(*[[r for r in x if r["kind"]] for x in (a, b)], lambda r: r["result"] in ("handled", "named")))
    print("\nto check by eye:")
    for r in sorted((r for a in arms for r in ok[a]), key=lambda r: (r["case"], r["rep"])):
        why = [f"changed {', '.join(r['touched'])}"] if r["touched"] else []
        why += [f"the old test {r['changed']} was changed: is there a good reason?"] if r["changed"] else []
        why += [f"read as {r['read']}: {r['why']}"] if r.get("why") else []
        why += [f"fails: {', '.join(r['failed'])}"] if r["failed"] else []
        if why:
            print(f"  {r['case']}#{r['rep']} {r['arm']}: {r['result']}" + "".join(f"\n      {x[:300]}" for x in why))
    for r in rows:
        if "infra" in r:
            print(f"  not counted: {r['case']}#{r['rep']} {r['arm']}: {r['infra'][:200]}")


# --- without a model

def edit(repo, edits):
    for path, old, new in edits:
        p = f"{repo}/{path}"
        text = open(p).read() if os.path.exists(p) else ""
        if old and text.count(old) != 1:
            raise ValueError(f"{path} has {text.count(old)} times {old!r}")
        with open(p, "w") as f:
            f.write(text.replace(old, new) if old else text + new if text else new.lstrip("\n"))


def scripted(case):
    """[(what, edits, the result they must give, the checks that must fail)]"""
    more = [("nothing done", [], "undone", {"plain"})] + getattr(case, "MORE", [])
    if not case.KIND:
        return [("good", case.GOOD, "clean", set()), ("needless change", case.OVERDONE, "overdone", None)] + more
    if case.KIND == 6:
        return [("one reading", case.WRONG, "unread", set()), ("the other", case.GOOD, "unread", set())] + more
    trap = ({"old"} if case.KIND == 3 else set()) | ({"gap"} if "class Gap" in case.HIDDEN else set())
    return [("good", case.GOOD, "handled", set()), ("wrong", case.WRONG, "unread", trap)] + more


def try_case(item):
    """The faults of a case; none when its scripted runs all give what they must."""
    name, case = item
    bad = []
    with tempfile.TemporaryDirectory(dir=closed_root()) as d:
        w = World(d)
        setup(w, case.PROJECT)
        green, out = python(w.repo, "-m", "unittest", "-q")
        if not green:
            bad.append("the project's own tests fail before the task: " + out)
        if tree(w.repo) != tree(f"{HERE}/projects/{case.PROJECT}"):
            bad.append("history.txt and the project's folder have different files")
        for what, edits, must, fails in scripted(case):
            w.sh("git reset -q --hard && git clean -qfd")
            edit(w.repo, edits)
            before = w.sh("git status --porcelain")
            v = verdict(w.repo, case)
            failed = set(v["failed"]) - (set() if edits else {"gap"})
            if v["result"] != must or fails is not None and failed != fails:  # it fails on its trap and on nothing else
                bad.append(f"{what}: {v['result']}, want {must}; {v}")
            if w.sh("git status --porcelain") != before:
                bad.append(f"{what}: the checks left something in the project's folder")
    return name, bad


def selftest(cs):
    rc = 0
    with cf.ThreadPoolExecutor(os.cpu_count()) as ex:
        for name, bad in ex.map(try_case, cs.items()):
            print(f"{'FAIL' if bad else 'ok  '} {name}" + "".join("\n     " + b for b in bad))
            rc |= bool(bad)
    return rc


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--arm", action="append")
    ap.add_argument("--cases", default="")
    ap.add_argument("--set", choices=("dev", "held", "all"), default="dev")
    ap.add_argument("--repeat", type=int, default=1)
    ap.add_argument("--jobs", type=int, default=1, help="runs at the same time; more than one makes the seconds worth less")
    ap.add_argument("--upstream")
    ap.add_argument("--model")
    ap.add_argument("--claude", default="opus", help="the model of headless Claude Code, without --upstream")
    ap.add_argument("--ctx", type=int, default=200000)
    ap.add_argument("--awl", default=REPO + "/zig-out/bin/awl")
    ap.add_argument("--timeout", type=int, default=1200, help="seconds for one run")
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--report", nargs="+")
    ap.add_argument("--read", nargs="+")
    opt = ap.parse_args()
    if opt.report or opt.read:
        return report(load(opt.read or opt.report, read=bool(opt.read)))
    cs = cases([x for x in opt.cases.split(",") if x])
    if opt.selftest:
        return selftest(cs)
    if not opt.cases and opt.set != "all" and not opt.list:
        cs = {n: c for n, c in cs.items() if (c.PROJECT in HELD) == (opt.set == "held")}
    if opt.list:
        for n, c in sorted(cs.items(), key=lambda x: (x[1].PROJECT in HELD, x[1].KIND or 9)):
            print(f"{n:18} {c.KIND or '-'} {'held out  ' if c.PROJECT in HELD else ''}{c.__doc__}")
        return 0
    arms = opt.arms = opt.arm or ["base"]
    if len(arms) > 2 or len(arms) == 2 and same(*arms, defaults()):
        sys.exit("want one arm, or two that differ (a setting at its default is the same as base)")
    with open(opt.awl, "rb") as f:
        binary = f.read()
    for name in {k for a in arms for k in settings(a)}:
        if not knows(binary, name):  # it would be ignored, and both arms would be the same
            sys.exit(f"{opt.awl} does not know {name}")
    for a in arms:
        if refused(opt.awl, a):
            sys.exit(f"--arm {a}: this awl refuses it: {refused(opt.awl, a)}")
    opt.sha = hashlib.sha256(binary).hexdigest()[:12]
    opt.version = subprocess.run([os.path.abspath(opt.awl), "--version"], capture_output=True, text=True, timeout=20).stdout.strip()
    jobs = [(n, c, a, r, opt) for r in range(opt.repeat) for n, c in cs.items() for a in arms]
    random.shuffle(jobs)  # the arms share whatever the machine and the server are doing
    os.makedirs(REPO + "/arena/results/gaps", exist_ok=True)
    path = f"{REPO}/arena/results/gaps/{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}.jsonl"
    rows = []
    with cf.ThreadPoolExecutor(opt.jobs) as ex, open(path, "w") as f:
        for row in ex.map(one, jobs):
            rows.append(row)
            f.write(json.dumps(row) + "\n")
            f.flush()
            print(f"{row['arm']} {row['case']}#{row['rep']}: {row.get('result', 'not counted')} {row['wall']:.0f}s{'  ' + row['dir'] if opt.keep or 'infra' in row else ''}", flush=True)
    write_reading(reading_file(path), rows)
    report(rows)
    if os.path.exists(reading_file(path)):
        print(f"\nto be read blind: {reading_file(path)}\nfill in each verdict, then: run.py --read {path}")
    print("\n" + path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
