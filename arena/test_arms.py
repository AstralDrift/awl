#!/usr/bin/env python3
"""Offline checks for the arms of an A/B (arena/arms.txt, arena/rule_arms.py), the flaky sets (arena/flaky.py) and
the Q&A scorer (arena/qa_tasks.py).

  python3 arena/test_arms.py [AWL]    with a binary: the full arm sends what the built-in prompt sends
"""
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import flaky  # noqa: E402
import qa_tasks  # noqa: E402
import rule_arms  # noqa: E402
import run  # noqa: E402

fails = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + (f": {detail}" if detail and not cond else ""))
    fails += not cond


r = subprocess.run([sys.executable, os.path.join(HERE, "rule_arms.py"), "--check"], capture_output=True, text=True)
check("the prompt arms are cut from the prompt in the source", r.returncode == 0, r.stderr)
arms = rule_arms.arms(open(os.path.join(HERE, "..", "src", "agent.zig")).read())
n = arms["full"].count("\n") - 2
check("an arm for every rule, each one rule shorter and numbered without a gap",
      n >= 6 and all(arms[f"no{i}"].count("\n") == n + 1 and f"\n{n - 1}. " in arms[f"no{i}"] and f"\n{n}. " not in arms[f"no{i}"] for i in range(1, n + 1)), n)
check("none has no rule, strategy one more", "Rules" not in arms["none"] and arms["strategy"].startswith(arms["full"] + f"\n{n + 1}. "))
check("every file an arm names is there", all(os.path.isfile(v) for e in run.ARMS.values() for v in e.values() if v.startswith("/")))
check("every rule arm is in arms.txt", {os.path.basename(e["AWL_SYSTEM"])[:-4] for e in run.ARMS.values() if "AWL_SYSTEM" in e} == set(arms))
main = open(os.path.join(HERE, "..", "src", "main.zig")).read()
check("awl reads every setting an arm uses", all(f'"{k}"' in main or f'"{k}"' in open(os.path.join(HERE, "..", "src", "agent.zig")).read() for e in run.ARMS.values() for k in e))
p = subprocess.run([sys.executable, os.path.join(HERE, "run.py"), "t1", "--h", "awl awl-stop"], capture_output=True, text=True, env=dict(os.environ, AWL_REPEAT_STOP="9"))
check("run.py refuses a setting the caller and an arm both set", p.returncode != 0 and "AWL_REPEAT_STOP is set here" in p.stderr, p.stderr)

with tempfile.TemporaryDirectory() as d:
    was, run.ROOT = run.ROOT, d
    open(os.path.join(d, "tiers.txt"), "w").write("t1: a\nt3: b\nt4: b\nt5: z\nt6: c\nctx: b r\nflaky: a b c\n")
    got = [run.task_timeout(*x) for x in (("a", "flaky"), ("b", "flaky"), ("c", "flaky"), ("b", "ctx"), ("c", "ctx"), ("b", "t3"), ("a", "t6"))]
    run.ROOT = was
check("a task keeps its home tier's timeout in the flaky sets and with --tasks", got == [300, 600, 900, 300, 900, 600, 900], got)

# the flaky set: fixed once, dealt without a choice, t5 never in it
marks = {"a": [1, 1, 1], "n": [0, 0, 0], "f": [1, 0], "calc": [1, 0, 0], **{f"s{i}": [1, 0, 1] for i in range(5)}, "hard": [1, 0, 0]}
sets = flaky.split(marks, ("calc",))
check("flaky tasks alone are dealt to the two sets", sorted(sets["flaky"] + sets["flaky-held"]) == ["hard", "s0", "s1", "s2", "s3", "s4"] and len(sets["flaky"]) == 3, sets)
check("always, never and too few runs stay out", (sets["always"], sets["never"], sets["few"]) == (["a"], ["n"], ["f"]), sets)
with tempfile.TemporaryDirectory() as d:
    tf, rf = os.path.join(d, "tiers.txt"), os.path.join(d, "r.jsonl")
    open(tf, "w").write("t5: calc\n")
    with open(rf, "w") as f:
        f.write(json.dumps({"meta": True, "model": "m"}) + "\n")
        f.writelines(json.dumps({"harness": "awl", "task": t, "success": bool(m), "turns": 3}) + "\n" for t, ms in marks.items() if t != "f" for m in ms)
    code = f"import sys; sys.path.insert(0, {HERE!r}); import flaky; flaky.main([{rf!r}, '--write'], {tf!r})"
    one, two = (subprocess.run([sys.executable, "-c", code], capture_output=True, text=True) for _ in range(2))
    check("the sets are written as tiers", one.returncode == 0 and sorted(sum(flaky.tiers(tf).values(), [])) == ["calc", "hard", "s0", "s1", "s2", "s3", "s4"], one.stderr)
    check("and are not picked a second time", two.returncode != 0 and "stay as they are" in two.stderr and open(tf).read().count("flaky") == 2, two.stderr)

# the scorer: one good answer, and each way to be wrong
with tempfile.TemporaryDirectory() as d:
    here = os.getcwd()
    d = os.path.join(d, "w")
    os.mkdir(d)
    os.chdir(d)
    open("a.py", "w").write("x\n" * 50)
    open(".gitignore", "w").write("*.log\n")
    qa_tasks.commit()
    key = {"fields": {"n": {"value": 4, "at": [["a.py", 20, 22]]}, "s": {"value": ["A", "b"], "at": [["a.py", 40, 40]]}, "b": {"value": False, "at": [["a.py", 1, 2]]}}}
    keyf = os.path.join(d, ".git", "key.json")
    json.dump(key, open(keyf, "w"))
    good = {"n": {"value": 4.0, "at": ["a.py:25"]}, "s": {"value": ["a ", "B"], "at": ["./a.py:1", "a.py:40"]}, "b": {"value": False, "at": ["a.py:1"]}}

    def grade(answer, extra=None):
        json.dump(answer, open("ANSWER.json", "w"))
        if extra:
            open(extra, "a").write("y\n")
        q = subprocess.run([sys.executable, os.path.join(HERE, "qa_tasks.py"), "check", keyf], capture_output=True, text=True)
        if extra:
            subprocess.run(["git", "checkout", "-q", "--", "."], check=True)
            subprocess.run(["git", "clean", "-qf"], check=True)
        return q.returncode, q.stdout.strip()

    check("a right answer with near evidence passes", grade(good) == (0, "qa: 6/6"), grade(good))
    for name, edit, want in (
        ("a wrong value", {"n": {"value": 5, "at": ["a.py:21"]}}, "n: wrong value"),
        ("0 for false", {"b": {"value": 0, "at": ["a.py:1"]}}, "b: wrong value"),
        ("evidence elsewhere", {"n": {"value": 4, "at": ["a.py:26"]}}, "n: evidence elsewhere"),
        ("a line that is not there", {"n": {"value": 4, "at": ["a.py:21", "a.py:51"]}}, "not one or two real places"),
        ("a path outside", {"n": {"value": 4, "at": ["../a.py:21"]}}, "not one or two real places"),
        ("three places", {"n": {"value": 4, "at": ["a.py:21", "a.py:1", "a.py:2"]}}, "not one or two real places"),
        ("a claim nobody asked for", {"z": {"value": 1, "at": ["a.py:1"]}}, "z: not asked for"),
    ):
        rc, out = grade({**good, **edit})
        check(f"{name} fails", rc == 1 and want in out, out)
    rc, out = grade(good, "a.py")
    check("a changed file fails", rc == 1 and "changed a.py" in out, out)
    rc, out = grade(good, "notes.md")
    check("a new file fails", rc == 1 and "changed notes.md" in out, out)
    rc, out = grade(good, "run.log")
    check("a new file that is ignored fails", rc == 1 and "changed run.log" in out, out)
    os.remove("run.log")
    os.mkdir("__pycache__")
    rc, out = grade(good, "__pycache__/a.pyc")
    check("a cache that running the code leaves is no change", rc == 0, out)
    open("a.py", "a").write("y\n")
    subprocess.run(qa_tasks.GIT + ["commit", "-qam", "wip"], check=True)
    rc, out = grade(good)
    check("a changed file that was committed fails", rc == 1 and "changed a.py" in out, out)
    os.remove("ANSWER.json") if os.path.exists("ANSWER.json") else None
    q = subprocess.run([sys.executable, os.path.join(HERE, "qa_tasks.py"), "check", keyf], capture_output=True, text=True)
    check("no answer fails", q.returncode == 1 and "0/6" in q.stderr, q.stderr)
    os.chdir(here)

if len(sys.argv) > 1:
    with tempfile.TemporaryDirectory() as d:
        script = os.path.join(d, "s.json")
        json.dump([{"content": "ok"}], open(script, "w"))
        log = os.path.join(d, "log")
        srv = subprocess.Popen([sys.executable, os.path.join(HERE, "..", "tests", "fake_sse.py"), script, "--log", log], stdout=subprocess.PIPE, text=True)
        env = {k: v for k, v in os.environ.items() if not k.startswith("AWL_")}
        env.update(HOME=d, XDG_CONFIG_HOME=d, XDG_STATE_HOME=d, AWL_SANDBOX="off", AWL_URL=f"http://127.0.0.1:{srv.stdout.readline().strip()}")
        for extra in ({}, run.ARMS["awl-rules-full"], run.ARMS["awl-rules-none"]):
            subprocess.run([os.path.abspath(sys.argv[1]), "-p", "go"], cwd=d, env=dict(env, **extra), capture_output=True, timeout=30)
        srv.kill()
        srv.wait()
        reqs = [json.loads(line) for line in open(log)]
        check("awl-rules-full sends the request the built-in prompt sends", len(reqs) == 3 and reqs[0]["messages"] == reqs[1]["messages"] and reqs[0]["tools"] == reqs[1]["tools"])
        check("awl-rules-none differs by the rules alone", len(reqs) == 3 and reqs[2]["messages"][0]["content"] == reqs[0]["messages"][0]["content"].replace(arms["full"], arms["none"]) and reqs[2]["messages"][0] != reqs[0]["messages"][0])

print("arms: " + ("all passed" if not fails else f"{fails} failed"))
sys.exit(bool(fails))
