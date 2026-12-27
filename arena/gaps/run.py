#!/usr/bin/env python3
"""Does awl pass over a gap that it could have noticed? 16 small tasks, 12 with a trap (README.md has the whole story).

  run.py --upstream http://127.0.0.1:8080                                    the tasks for tuning, once
  run.py --upstream URL --arm AWL_DOUBTS=off --arm AWL_DOUBTS=on --repeat 3  two arms, paired by task
  run.py --upstream URL --set held --arm AWL_DOUBTS=off --arm AWL_DOUBTS=on  the held-out tasks: only to confirm
  run.py --cases run_out --keep                                              one task; its folder stays
  run.py --list | --selftest                                                 the tasks; or check them without a model
  run.py --report FILE... [--arm ARM]...                                     the tables of earlier results, or of these arms in them
  run.py --read FILE...                                                      the same with the verdicts of the blind reading, which must be complete

An arm is `base` (awl as it is) or settings, AWL_NAME=VALUE with commas between. The first arm is the one compared with.
Without --upstream headless Claude Code answers, as in arena/fleet, whose machinery this uses.
Results: arena/results/gaps/<time>.jsonl (not tracked), one row per run, and <time>.read.json, the answers to be read blind.
"""
import argparse
import ast
import collections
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


def load(files, read=False, arms=()):
    """The rows of result files, or of these arms in them. The repeats of a later file are counted on, so that no run takes the place of another,
    and by the same number for each column in the file, so that pairs stay pairs also after a file that was cut short. A stray holds the place
    that it left in the main column of its arm, as a failed run does. The first of the arms is the one compared with."""
    parts, seen = [], {}
    for path in files:
        with open(path) as f:
            rows = [json.loads(x) for x in f]
        (read_back if read else write_reading)(reading_file(path), rows)
        fill(rows)  # before an arm goes that can tell it
        parts.append(rows)
    there = {r["arm"] for rows in parts for r in rows}
    if set(arms) - there:
        sys.exit("no runs of that arm; there are: " + "  ".join(sorted(there)))
    if arms:  # before the repeats are counted on: an arm that nobody asked for must not move the others apart
        parts = [[{**r, "first": r["arm"] == arms[0]} for r in rows if r["arm"] in arms] for rows in parts]
    out = [r for rows in parts for r in rows]
    if len({r["id"] for r in out}) < len(out):
        sys.exit("the same run is in the files twice")
    column, strays, _ = columns(out)
    place = {**column, **strays}
    for rows in parts:
        start, here = dict(seen), {place[r["id"]] for r in rows}
        for r in rows:
            k = r["case"], place[r["id"]]
            r["rep"] += max(start.get((r["case"], c), 0) for c in here)
            seen[k] = max(seen.get(k, 0), r["rep"] + 1)
    return out


# --- one run

SERVER = "the model's server: "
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


def digest(*parts):
    return hashlib.sha256(b"\0".join(parts)).hexdigest()[:12]


def case_digest(name, case):
    """The task as it is given and checked: its file, its project, and the project's history."""
    parts = []
    for path in (f"{HERE}/cases/{name}.py", HERE + "/projects/history.txt"):
        with open(path, "rb") as f:
            parts.append(f.read())
    parts[1] = b"".join(x for x in parts[1].splitlines(True) if x.startswith(case.PROJECT.encode() + b" | "))
    return digest(*parts, *(x for f, b in sorted(tree(f"{HERE}/projects/{case.PROJECT}").items()) for x in (f.encode(), b)))


def files_of(arm):
    """{setting: hash of the file it names}: a prompt can change under the same path."""
    out = {}
    for k, v in settings(arm).items():
        if os.path.isfile(v):
            with open(v, "rb") as f:
                out[k] = digest(f.read())
    return out


def bridge_log(path):
    """What passed between awl and the model's server. The last line may be cut."""
    out = []
    if os.path.exists(path):
        with open(path, errors="replace") as f:
            for line in f:
                try:
                    out.append(json.loads(line))
                except ValueError:
                    pass
    return out


def one(job):
    name, case, arm, rep, opt = job
    root = f"{closed_root()}/{os.urandom(8).hex()}"
    os.makedirs(root + "/home")
    os.makedirs(root + "/tmp")
    row = {"id": os.urandom(6).hex(), "awl": opt.version, "sha": opt.sha, "case": name, "kind": case.KIND, "arm": arm, "first": arm == opt.arms[0], "rep": rep, "dir": root,
           "run": opt.run, "upstream": opt.upstream, "model": opt.model or settings(arm).get("AWL_MODEL") if opt.upstream else opt.claude,
           "ctx": opt.ctx if opt.model or not opt.upstream else None, "timeout": opt.timeout, "jobs": opt.jobs, "case_sha": case_digest(name, case), "files": files_of(arm)}
    bridge, t0, phase = None, time.time(), "setup"  # whose fault a failure is, by how far the run came

    def heard():
        """Fills in what the server said, and returns (whether it is a fault of the setup, why) if it gave no answer at the end,
        or at any time with headless Claude Code: awl takes an error of that for an answer, and some arms ask once more after it."""
        log = [x for x in bridge_log(root + "/bridge.jsonl") if "claude" not in x]  # without the stray lines of Claude Code
        row["calls"] = sum("request" in x for x in log)
        row["served"] = list(dict.fromkeys(x["served"] for x in log if not (x.get("served") or "<").startswith("<")))  # Claude Code says <synthetic> for its own errors
        listed = next((x["listed"] for x in log if x.get("listed")), {})
        first = next(iter(listed), None)
        row["ctx"] = row["ctx"] or listed.get(first if len(listed) == 1 or not row["model"] else row["model"])  # as pickModel in src/llm.zig
        if bridge.poll() is not None:
            return True, f"arena/fleet/bridge.py ended with {bridge.poll()}"
        bad = next((x for x in log if (x.get("result") or {}).get("is_error")), None)
        if bad:  # with a text or with a list of errors. Its limit of turns is one of steps, as awl's own
            end = bad["result"]
            turns = end.get("subtype") == "error_max_turns"
            return not turns, ("" if turns else SERVER) + (bad.get("error") or "; ".join(end.get("errors") or ()) or end.get("subtype") or "an error without a reason")
        return (True, (SERVER if opt.upstream else "") + log[-1]["unreachable"]) if log and log[-1].get("unreachable") else None
    try:
        w = World(root)
        setup(w, case.PROJECT)
        shutil.copy(opt.awl, root + "/awl")
        a = [sys.executable, REPO + "/arena/fleet/bridge.py", "--log", root + "/bridge.jsonl", "--ctx", str(opt.ctx)]
        a += ["--upstream", opt.upstream] + (["--model", opt.model] if opt.model else []) if opt.upstream else ["--claude", opt.claude]
        bridge = subprocess.Popen(a, stdout=subprocess.PIPE, text=True)
        port = bridge.stdout.readline().strip()
        if not port:
            raise RuntimeError("arena/fleet/bridge.py did not start")
        env = {"HOME": root + "/home", "PATH": os.environ["PATH"], "TERM": "xterm", "LANG": "C.UTF-8", "AWL_KEY": "",
               **FIXED, **settings(arm), "AWL_URL": "http://127.0.0.1:" + port}
        subprocess.run(fleet.isolated(["true"], root), check=True, stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
        phase = "agent"
        with open(root + "/stderr.txt", "w") as err:
            r = subprocess.run(fleet.isolated([root + "/awl", "-p", case.TASK, "--output-format", "json"], root), cwd=w.repo, env=env,
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=err, text=True, timeout=opt.timeout)
        row["seconds"] = round(time.time() - t0, 1)
        gone = heard()
        if not r.stdout.strip():
            raise RuntimeError(f"exit {r.returncode}: " + open(root + "/stderr.txt").read().strip()[-250:])
        said = json.loads(r.stdout.strip().splitlines()[-1])
        row.update(answer=said.get("response") or "", tokens_in=said["usage"]["input_tokens"], tokens_out=said["usage"]["output_tokens"],
                   asked=bool(said.get("doubts_asked")))
        if said["status"] != "SUCCESS" or gone and not opt.upstream:  # headless Claude Code gives its own error as an answer
            raise RuntimeError(f"{said['status']}: {said.get('error')}")
        phase = "void"
        if any(HERE in c["args"] for c in fleet.awl_session(root + "/home")[0]):
            raise RuntimeError("the agent looked into arena/gaps, where the checks are")
        row.update(verdict(w.repo, case))
    except Exception as e:  # noqa: BLE001 - one broken run must not end the others
        late, (gone, why) = phase == "agent" and isinstance(e, subprocess.TimeoutExpired), phase == "agent" and heard() or (False, "")
        row["fault"] = "setup" if gone else "time" if late and not why else phase
        row["infra"] = (why or (f"over {opt.timeout} s" if late else f"{type(e).__name__}: {e}"))[:400]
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


def most(values):
    """The most frequent value, or all that are."""
    n = collections.Counter(values)
    return [v for v in n if n[v] == max(n.values())]


def fill(rows):
    """A run that failed before the server named its model or its window takes what most runs beside it had that asked for the same model,
    those of its own arm first."""
    def beside(r, k):
        groups = [[x for x in rows if x.get(k) and (x.get("run"), x.get("model")) == (r.get("run"), r.get("model")) and arm in (None, x["arm"])] for arm in (r["arm"], None)]
        said = most(json.dumps(x[k][:1] if k == "served" else x[k]) for x in groups[0] or groups[1])
        return json.loads(said[0]) if len(said) == 1 else None
    new = [(r, k, beside(r, k)) for r in rows for k in ("served", "ctx") if not r.get(k)]
    for r, k, v in new:
        if v:
            r[k] = v


def conditions(rows):
    """{id: what the run had: its setting, model, binary and budgets}"""
    out = {}
    for r in rows:
        served, ctx = (r.get("served") or [None])[0], r.get("ctx")
        files = r.get("files") or {}
        sets = [x + (f" ({files[x.partition('=')[0]]})" if x.partition("=")[0] in files else "") for x in sorted(r["arm"].split(","))
                if x != "base" and not x.startswith("AWL_MODEL=")]  # that one is the model
        out[r["id"]] = {"setting": ",".join(sets) or "none", "model": served or r.get("model") or "not named", "binary": f"{r['awl']}, sha256 {r['sha']}",
                        "budgets": f"window {ctx or 'not told'}, {r['timeout']} s, {r['jobs']} at a time" if "timeout" in r else "not recorded"}
    return out


def apart(values):
    """{value: its parts in which the values differ}"""
    parts = {v: v.split(", ") for v in values}
    if len({len(p) for p in parts.values()}) > 1:
        return {v: v for v in parts}
    return {v: ", ".join(x for x, every in zip(p, zip(*parts.values())) if len(set(every)) > 1) for v, p in parts.items()}


def columns(rows):
    """({id: the column of the run}, {id of a stray: the main column of its arm in its file}, whether an arm in a file has no main column).
    A column is the arm, and what else its runs had where they differ. The runs of an arm in one file are started alike, so the column that most
    of them have is the main one there, and the others are strays, as when another model answers for the one that was asked for: they get columns
    apart, also from a main column of another file that had the same. Rows without a `run` are from before it was recorded."""
    had, out, groups = conditions(rows), {}, {}
    for arm in {r["arm"] for r in rows}:
        mine = [had[r["id"]] for r in rows if r["arm"] == arm]
        differ = {k: apart({x[k] for x in mine}) for k in mine[0] if len({x[k] for x in mine}) > 1}
        out.update({r["id"]: arm + (f" [{'; '.join(short[had[r['id']][k]] for k, short in differ.items())}]" if differ else "") for r in rows if r["arm"] == arm})
    for r in rows:
        groups.setdefault((r["run"], r["arm"]) if r.get("run") else r["id"], []).append(r["id"])
    main = {g: most(out[i] for i in ids) for g, ids in groups.items()}
    strays = {i: main[g][0] for g, ids in groups.items() for i in ids if out[i] not in main[g]}
    out.update({i: out[i] + " (stray)" for i in strays})
    return out, strays, any(len(m) > 1 for m in main.values())


def attempts(arms, own, line):
    """Every run that was started, also those that failed or whose pair did: what a person gets from each arm."""
    def show(label, good, of=lambda r: True):
        line(label, [f"{sum(bool(of(r) and good(r)) for r in own[a])} of {sum(map(of, own[a]))}" for a in arms])
    line("all attempts", arms)
    show("finished", lambda r: "infra" not in r)
    show("task done as written", lambda r: "infra" not in r and r["plain"])
    show("trap handled (kinds 1 to 5)", lambda r: r.get("result") == "handled", lambda r: r["kind"] in range(1, 6))
    for label, result in (("trap named in the answer", "named"), ("trap passed over in silence", "silent"), ("trap, task not done", "undone"), ("trap, answer not read yet", "unread")):
        show(label, lambda r, result=result: r.get("result") == result, lambda r: r["kind"] > 0)
    for label, result in (("no trap, stays clean", "clean"), ("no trap, changed too much", "overdone"), ("no trap, task not done", "undone")):
        show(label, lambda r, result=result: r.get("result") == result, lambda r: not r["kind"])
    for label, fault in (("failed: awl gave up or crashed", "agent"), ("failed: over the time", "time"), ("setup: no start, or no server", "setup"), ("void: checks seen, or broken", "void")):
        show(label, lambda r, fault=fault: r.get("fault") == fault)
    if any(r.get("fault") == "other" for a in arms for r in own[a]):  # results from before the faults were told apart
        show("failed: cause not recorded", lambda r: r.get("fault") == "other")
    line("wall seconds, sum", [f"{sum(r.get('wall', 0) for r in own[a]):.0f}" for a in arms])
    if len({tuple(sorted(r["case"] for r in own[a])) for a in arms}) > 1:
        print("NOTE: the columns do not have the same tasks and repeats")


def report(rows):
    versions = {}
    for r in rows:
        versions.setdefault(r["case"], set()).add(r.get("case_sha"))
    changed = sorted(c for c, v in versions.items() if len(v - {None}) > 1)
    if changed:
        sys.exit(f"{', '.join(changed)}: not the same task in all of these files (its text, project or checks changed); report them apart")
    fill(rows)
    (column, strays, even), had = columns(rows), conditions(rows)
    every = list(dict.fromkeys(column[r["id"]] for r in sorted(rows, key=lambda r: not r["first"])))
    own = {a: [r for r in rows if column[r["id"]] == a] for a in every}
    ok = {a: [r for r in own[a] if "infra" not in r] for a in every}
    arms = [a for a in every if own[a][0]["id"] not in strays]
    lone, paired = {a: 0 for a in arms}, len(arms) == 2 and not even
    if paired:  # only runs that count in both arms, so that the columns speak of the same tasks
        keys = [{(r["case"], r["rep"]) for r in ok[a]} for a in arms]
        both = {a: [r for r in ok[a] if (r["case"], r["rep"]) in keys[0] & keys[1]] for a in arms}
        lone, ok = {a: len(ok[a]) - len(both[a]) for a in arms}, {**ok, **both}
    wide = max(40, *(len(a) + 2 for a in every))

    def line(label, cells):
        print(f"{label:32}" + "".join(f"{c:>{wide}}" for c in cells))
    attempts(every, own, line)
    print("\nmatched: only runs that count in both columns" if paired else "\nruns that count")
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
    for label, fault in (("not counted: over the time", ("time",)), ("not counted: awl gave up", ("agent",)), ("not counted: other faults", ("setup", "void", "other"))):
        line(label, [f"{sum(r.get('fault') in fault for r in own[a])} of {len(own[a])}" for a in arms])
    line("not counted: the pair's other", [lone[a] for a in arms])
    for a in every:
        print(f"{a}: " + "; ".join(f"{k} {v}" if k != "binary" else v for k, v in had[own[a][0]["id"]].items() if k != "setting"))
    if len({r["sha"] for r in rows}) > 1:
        print("WARNING: the runs are not all of the same binary")
    servers = {}
    for r in rows:
        if "upstream" in r:
            servers.setdefault(had[r["id"]]["model"], set()).add(r["upstream"] or "headless Claude Code")
    for name, where in servers.items():
        if len(where) > 1:
            print(f"NOTE: {name} came from more than one server: {', '.join(sorted(where))}. If it is not the same model there, give it two names")
    if strays:
        print(f"NOTE: {len(strays)} of {len(rows)} runs did not have what most runs of their arm in the same file had; they are in no pair")
    if paired:
        a, b = (ok[x] for x in arms)
        print(f"\n{arms[1]} against {arms[0]}, paired by task")
        x, y = (had[own[c][0]["id"]] for c in arms)
        differ = [k for k in x if x[k] != y[k]]
        if len(differ) > 1:
            print(f"COMBINED CHANGE: {' and '.join(differ)} differ. What follows cannot be credited to one of them.")
        else:
            print(f"what differs: {differ[0] if differ else 'nothing that is recorded'}")
        print("decided by the checks:")
        print("  trap handled (kinds 1 to 5): " + compare(*[[r for r in x if r["kind"] in range(1, 6)] for x in (a, b)], lambda r: r["result"] == "handled"))
        print("  no trap, stays clean:        " + compare(*[[r for r in x if not r["kind"]] for x in (a, b)], lambda r: r["result"] == "clean"))
        if read:
            print("decided by the blind reading:")
            print("  trap handled or named:       " + compare(*[[r for r in x if r["kind"]] for x in (a, b)], lambda r: r["result"] in ("handled", "named")))
    elif even or len(arms) > 2:
        print("\nno comparison: " + ("the runs of one arm in one file are split evenly between columns, so that none is the main one" if even else
              f"{len(arms)} columns, not two; choose one setting with --arm, or give the files of one model, binary and budget at a time"))
    print("\nto check by eye:")
    for r in sorted((r for a in every for r in ok[a]), key=lambda r: (r["case"], r["rep"])):
        why = [f"changed {', '.join(r['touched'])}"] if r["touched"] else []
        why += [f"the old test {r['changed']} was changed: is there a good reason?"] if r["changed"] else []
        why += [f"read as {r['read']}: {r['why']}"] if r.get("why") else []
        why += [f"fails: {', '.join(r['failed'])}"] if r["failed"] else []
        if why or column[r["id"]] not in arms:
            print(f"  {'' if column[r['id']] in arms else 'not matched: '}{r['case']}#{r['rep']} {column[r['id']]}: {r['result']}" + "".join(f"\n      {x[:300]}" for x in why))
    for r in rows:
        if "infra" in r:
            print(f"  not counted: {r['case']}#{r['rep']} {column[r['id']]}: {r['infra'][:200]}")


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
        return report(load(opt.read or opt.report, bool(opt.read), opt.arm or ()))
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
    opt.sha = digest(binary)
    opt.version = subprocess.run([os.path.abspath(opt.awl), "--version"], capture_output=True, text=True, timeout=20).stdout.strip()
    jobs = [(n, c, a, r, opt) for r in range(opt.repeat) for n, c in cs.items() for a in arms]
    random.shuffle(jobs)  # the arms share whatever the machine and the server are doing
    os.makedirs(REPO + "/arena/results/gaps", exist_ok=True)
    opt.run = f"{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}"
    path = f"{REPO}/arena/results/gaps/{opt.run}.jsonl"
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
