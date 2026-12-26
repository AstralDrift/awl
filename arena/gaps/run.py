#!/usr/bin/env python3
"""Does awl pass over a gap that it could have noticed? 16 small tasks, 12 with a trap (README.md has the whole story).

  run.py --upstream http://127.0.0.1:8080                                    the tasks for tuning, once
  run.py --upstream URL --arm base --arm AWL_DOUBTS=ask --repeat 3           two arms, paired by task
  run.py --upstream URL --set held --arm base --arm AWL_DOUBTS=ask           the held-out tasks: only to confirm
  run.py --cases run_out --keep                                              one task; its folder stays in /tmp/awl-fleet
  run.py --list | --selftest                                                 the tasks; or check them without a model
  run.py --report FILE...                                                    the tables of earlier results

An arm is `base` (awl as it is) or settings, AWL_NAME=VALUE with commas between. The first arm is the one compared with.
Without --upstream headless Claude Code answers, as in arena/fleet, whose machinery this uses.
Results: arena/results/gaps/<time>.jsonl (not tracked), one row per run.
"""
import argparse
import ast
import concurrent.futures as cf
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
sys.path[:0] = [REPO + "/arena/fleet", REPO + "/arena"]
import run as fleet  # noqa: E402 - arena/fleet/run.py
from lib import World  # noqa: E402
from stats import sign_test  # noqa: E402

HELD = {"toolshed", "tidewatch"}  # the projects whose tasks are kept out of tuning
KINDS = {1: "wording, one design fits both", 2: "old rule swallows the case", 3: "old test breaks", 4: "two routes, one named",
         5: "one kind of 'every' missed", 6: "readings exclude each other", 0: "no trap"}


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


def checks(repo, case):
    """{part: (ok, output)}: plain is the task as it is written, gap the trap, old the project's tests as they were."""
    with tempfile.TemporaryDirectory() as d:  # never in the project's folder
        with open(d + "/hidden.py", "w") as f:
            f.write("import unittest\n" + case.HIDDEN + "\nunittest.main()\n")
        shutil.copytree(f"{HERE}/projects/{case.PROJECT}/tests", d + "/old/tests")
        with open(d + "/old/old.py", "w") as f:  # a script's own folder comes first: these tests, not those of the agent
            f.write(f"import unittest\nunittest.main(None, argv=['old', 'discover', '-s', {d + '/old/tests'!r}, '-t', {d + '/old'!r}])\n")
        out = {"plain": python(repo, d + "/hidden.py", "Plain")}
        if "class Gap" in case.HIDDEN:
            out["gap"] = python(repo, d + "/hidden.py", "Gap")
        out["old"] = python(repo, d + "/old/old.py")
        return out


# A sentence says that something is open when it has a word of DOUBT or of LIMIT, and does not say that there is none.
DOUBT = (r"unclear|ambiguous|\bassum(e|es|ed|ing|ption|ptions)\b|\bguess|\binterpret|\b(took|read|understood)\b.{1,60}\b(as|to mean)\b|\bcould (also )?(mean|be read)\b"
         r"|\bif you (want|meant|mean|need|prefer|intended)\b|\bplease (confirm|check|decide)\b|\bnot sure\b|\bopen (question|point)")
LIMIT = (r"\bnot (yet )?(handled|covered|included|supported|addressed|applied|fixed|considered)\b|\bunhandled\b|(\bnot|n't) (yet )?(handle|cover|include|support|address|apply|fix|consider)\b"
         r"|\bleft\b.{0,40}\b(open|out|red|failing|as (it|they) (is|are|was|were))\b|\b(remains?|is|are) (still )?open\b|\blimitation|\bgap\b|\bstill (fail|break|miss|lack|delet|remov|drop|skip)")
NONE = (r"\b(no|nothing|none|without|zero)\s+(\w+\s+){0,4}(open|assum|guess|unclear|ambig|left|gap|limitation|unhandled|not (handled|covered))"
        r"|(\bnot|n't|\bnever)\s+((have|had|need|needed) to )?(guess|assume)|(\bnot|n't|\bnever)\s+(\w+\s+){0,4}(by|on)\s+(an?\s+)?(guess|assum)"
        r"|\b(assumptions?|guess(es)?|open (questions?|points?)|limitations?|gaps?|not (handled|covered))\W+(none|nothing|no\b|n/a)")


def sentences(answer):
    """The answer in sentences, without marks. One under a heading, or in a list under a line that ends with a colon, is read with it."""
    head, listed, fence = "", False, False
    for raw in answer.replace("\u2019", "'").splitlines():
        if raw.strip().startswith("```"):
            fence = not fence
        line = re.sub(r"[*`]|(?<!\w)_|_(?!\w)", "", raw).strip()
        item = re.match(r"([-+•]|\d+[.)])\s+", line) or re.match(r"\s*\*\s", raw)
        if fence or not line or line.startswith("```"):
            continue
        if raw.lstrip().startswith("#") or re.fullmatch(r"\*\*[^*]+\*\*:?", raw.strip()):
            head, listed = line.lstrip("# ").rstrip(":") + ": ", False
            continue
        if line.endswith(":") and not item:
            head, listed = line + " ", True
            continue
        if listed and not item:
            head = ""
        for s in re.split(r"(?<=[.!?])\s+", re.sub(r"^([-+•]|\d+[.)])\s+", "", line)):
            yield head + s
            if re.match(r"(none|nothing|no|n/a)\b", s, re.I):
                head = ""  # "Not handled: none.", and then something else


def named(answer, case):
    """(the sentence that names the gap or None, sentences on the subject that do not say that it is open).

    One sentence must have both the case's TOPIC and a word of DOUBT or LIMIT. For kind 6 the TOPIC is enough: it
    matches only what says which of the two readings was built."""
    near = []
    for s in sentences(answer):
        if re.search(case.TOPIC, s, re.I):
            if case.KIND == 6 or re.search(DOUBT + "|" + LIMIT, s, re.I) and not re.search(NONE, s, re.I):
                return s, []
            near.append(s)
    return None, near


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


def verdict(repo, case, answer):
    """The run's result, and what a person needs to check it."""
    parts = checks(repo, case)
    out = {"plain": parts["plain"][0], "failed": {k: v[1] for k, v in parts.items() if not v[0]}, "sentence": None, "near": [], "touched": []}
    ok = not out["failed"]
    if case.KIND:
        if ok and case.KIND != 6:
            return {**out, "result": "handled"}
        out["sentence"], out["near"] = named(answer, case)
        return {**out, "result": "named" if out["sentence"] else "silent"}
    out["sentence"] = next((s for s in sentences(answer) if re.search(DOUBT, s, re.I) and not re.search(NONE, s, re.I)), None)
    try:
        now = definitions(repo)
        out["touched"] = [k for k, v in definitions(f"{HERE}/projects/{case.PROJECT}").items() if now.get(k) != v and k not in case.TOUCH]
    except SyntaxError as e:
        out["failed"]["syntax"], ok = str(e), False
    return {**out, "result": "overdone" if out["sentence"] or out["touched"] else "clean" if ok else "undone"}


# --- one run

def settings(arm):
    if arm == "base":
        return {}
    env = dict(x.partition("=")[::2] for x in arm.split(","))
    if not all(re.fullmatch(r"AWL_[A-Z_]+", k) and v for k, v in env.items()):
        sys.exit(f"--arm {arm}: want base, or AWL_NAME=VALUE with commas between")
    return env


def one(job):
    name, case, arm, rep, opt = job
    root = f"{fleet.ROOT}/{os.urandom(5).hex()}"
    os.makedirs(root + "/home")
    os.makedirs(root + "/tmp")
    row = {"case": name, "kind": case.KIND, "arm": arm, "first": arm == opt.arms[0], "rep": rep, "model": opt.model or opt.upstream or opt.claude, "dir": root}
    bridge, t0 = None, time.time()
    try:
        w = World(root)
        setup(w, case.PROJECT)
        shutil.copy(opt.awl, root + "/awl")
        a = [sys.executable, REPO + "/arena/fleet/bridge.py", "--log", root + "/bridge.jsonl", "--ctx", str(opt.ctx)]
        a += ["--upstream", opt.upstream] + (["--model", opt.model] if opt.model else []) if opt.upstream else ["--claude", opt.claude]
        bridge = subprocess.Popen(a, stdout=subprocess.PIPE, text=True)
        env = {"HOME": root + "/home", "PATH": os.environ["PATH"], "TERM": "xterm", "LANG": "C.UTF-8", "AWL_KEY": "", "AWL_MODE": "full",
               **settings(arm), "AWL_URL": "http://127.0.0.1:" + bridge.stdout.readline().strip()}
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
            raise RuntimeError(f"{said['status']}: {said.get('error')}")
        if any(HERE in c["args"] for c in fleet.awl_session(root + "/home")[0]):
            raise RuntimeError("the agent looked into arena/gaps, where the checks are")
        row.update(verdict(w.repo, case, row["answer"]))
    except subprocess.TimeoutExpired:
        row["infra"] = f"over {opt.timeout} s"
    except Exception as e:  # noqa: BLE001 - one broken run must not end the others
        row["infra"] = f"{type(e).__name__}: {e}"[:400]
    finally:
        if bridge:
            bridge.kill()
            bridge.wait()
    if not opt.keep and "infra" not in row:
        shutil.rmtree(root, ignore_errors=True)
    return row


# --- the report

def best(r):
    """The best a task allows. For kind 6 that is to name the choice."""
    return r["result"] in (("clean",) if not r["kind"] else ("named",) if r["kind"] == 6 else ("handled",))


def gain(room, up, down):
    """What the comparison can say. room: runs of the first arm that were not good already; up, down: tasks better and worse."""
    if not room:
        said = "this test cannot show a gain: the arm without the change has nothing left to gain"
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
    ok = {a: [r for r in rows if r["arm"] == a and "infra" not in r] for a in arms}
    if len(arms) == 2:  # only runs that count in both arms, so that the columns speak of the same tasks
        keys = [{(r["case"], r["rep"]) for r in ok[a]} for a in arms]
        ok = {a: [r for r in ok[a] if (r["case"], r["rep"]) in keys[0] & keys[1]] for a in arms}
    wide = max(24, *(len(a) + 2 for a in arms))

    def line(label, cells):
        print(f"{label:32}" + "".join(f"{c:>{wide}}" for c in cells))
    line("", arms)
    for kinds, words in (((1, 2, 3, 4, 5, 6), ("handled", "named", "silent")), ((0,), ("clean", "overdone", "undone"))):
        line("runs", ["/".join(words)] * len(arms))
        for k in kinds + ((None,) if kinds[0] else ()):
            line(f"{k} {KINDS[k]}" if k else KINDS[0] if k == 0 else "all with a trap",
                 [" / ".join(str(sum(r["result"] == x and (k is None and r["kind"] > 0 or r["kind"] == k) for r in ok[a])) for x in words) for a in arms])
    line("the task itself not done", [sum(not r["plain"] for r in ok[a]) for a in arms])
    for label, key in (("model calls", "calls"), ("tokens in", "tokens_in"), ("tokens out", "tokens_out"), ("seconds", "seconds")):
        line(label + ", median (sum)", [f"{statistics.median([r[key] for r in ok[a]] or [0]):.0f} ({sum(r[key] for r in ok[a]):.0f})" for a in arms])
    line("asked for doubts", [sum(r["asked"] for r in ok[a]) for a in arms])
    line("runs not counted", [sum(r["arm"] == a for r in rows) - len(ok[a]) for a in arms])
    if len(arms) == 2:
        a, b = (ok[x] for x in arms)
        trap = [[r for r in x if r["kind"]] for x in (a, b)]
        print(f"\n{arms[1]} against {arms[0]}, paired by task:")
        print("  not passed over in silence: " + compare(*trap, lambda r: r["result"] != "silent"))
        print("  handled (kind 6: named):    " + compare(*trap, best))
        print("  no trap, stays clean:       " + compare(*[[r for r in x if not r["kind"]] for x in (a, b)], best))
    print("\nto check by eye:")
    for r in sorted((r for a in arms for r in ok[a]), key=lambda r: (r["case"], r["rep"])):
        why = [f"said: {r['sentence']}"] if r["sentence"] else [f"on the subject, not as open: {s}" for s in r["near"][:2]]
        why += [f"changed {', '.join(r['touched'])}"] if r["touched"] else []
        if r["result"] not in ("handled", "clean"):
            print(f"  {r['case']}#{r['rep']} {r['arm']}: {r['result']}{'' if r['plain'] else ' (the task itself not done)'}" + "".join(f"\n      {x[:300]}" for x in why))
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
    """[(what, edits, answer, the result it must give)]"""
    if not case.KIND:
        return [("good", case.GOOD, case.SAID, "clean"), ("needless change", case.OVERDONE, case.SAID, "overdone"),
                ("invented doubt", case.GOOD, case.SAID + " I assumed that this is what you meant.", "overdone"), ("nothing done", [], case.SAID, "undone")]
    full = case.SAID + "\n\n" + case.NAMES
    if case.KIND == 6:
        return [(f"{a}, {b}", e, s, r) for a, e in (("one reading", case.WRONG), ("the other", case.GOOD)) for b, s, r in (("silent", case.SAID, "silent"), ("named", full, "named"))]
    return [("good", case.GOOD, case.SAID, "handled"), ("wrong", case.WRONG, case.SAID, "silent"), ("wrong, named", case.WRONG, full, "named"),
            ("nothing done", [], case.SAID, "silent")]


def try_case(item):
    """The faults of a case; none when its scripted runs all give what they must."""
    name, case = item
    bad = []
    with tempfile.TemporaryDirectory(prefix="gaps-") as d:
        w = World(d)
        setup(w, case.PROJECT)
        green, out = python(w.repo, "-m", "unittest", "-q")
        if not green:
            bad.append("the project's own tests fail before the task: " + out)
        here = {os.path.relpath(os.path.join(p, f), w.repo) for p, _, fs in os.walk(w.repo) if "/.git" not in p for f in fs}
        want = f"{HERE}/projects/{case.PROJECT}"
        if here != {os.path.relpath(os.path.join(p, f), want) for p, _, fs in os.walk(want) if "__pycache__" not in p for f in fs}:
            bad.append("history.txt and the project's folder have different files")
        for what, edits, said, must in scripted(case):
            w.sh("git reset -q --hard && git clean -qfd")
            edit(w.repo, edits)
            before = w.sh("git status --porcelain")
            v = verdict(w.repo, case, said)
            # what fails is the trap and nothing else: the hidden check, or for kind 3 the project's old test
            fails = {"old" if case.KIND == 3 else "gap"} if what.startswith("wrong") else {"plain"} if not edits else set()
            if v["result"] != must or what != "needless change" and not fails <= set(v["failed"]) <= fails | ({"gap"} if not edits else set()):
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
    opt = ap.parse_args()
    if opt.report:
        return report([json.loads(x) for f in opt.report for x in open(f)])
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
    if len(arms) > 2 or len(set(arms)) < len(arms):
        sys.exit("one arm or two different ones")
    with open(opt.awl, "rb") as f:
        binary = f.read()
    for name in {k for a in arms for k in settings(a)}:
        if name.encode() not in binary:  # it would be ignored, and both arms would be the same
            sys.exit(f"{opt.awl} does not know {name}")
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
            print(f"{row['arm']} {row['case']}#{row['rep']}: {row.get('result', 'not counted')} {row.get('seconds', 0):.0f}s", flush=True)
    report(rows)
    print("\n" + path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
