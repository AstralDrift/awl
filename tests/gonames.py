#!/usr/bin/env python3
"""Names in new Go test files (src/gonames.zig): before `awl -p` ends, the model is asked once to rename those another change
could add too. Usage: tests/gonames.py [path/to/awl] [part of a check's name]"""
import json
import os
import pty
import select
import signal
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
AWL = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/awl")
ONLY = sys.argv[2] if len(sys.argv) > 2 else ""
T = tempfile.TemporaryDirectory(prefix="awl-gonames.")
ASK = ("Before this is finished, one thing about the test files you added: in Go every top-level name in a package's tests is shared by all "
       "its files, and another change that adds one of the same name breaks the build of all of them. Keep the tests, and rename these the usual "
       "Go way, then run them once. A test is called TestSubject_Case, where Subject comes from its file's name and Case is what it checks: in "
       "retry_queue_test.go, TestRetryQueueStopsOnCancel becomes TestRetryQueue_StopsOnCancel. A helper, type or variable starts with the subject "
       "in lower case: retryQueueFixture. Do not say the same word twice in a name.")
END = "\nAfter that give your final answer again, all of it."
BAD = "package x\n\nfunc TestXStops(t *testing.T) {}\n\ntype gate struct{}\n"
FINE = "package x\n\nfunc TestX_Stops(t *testing.T) {}\n\ntype xGate struct{}\n"
FIRST, LAST, NEVER = {"content": "first answer"}, {"content": "last answer"}, {"content": "never asked for"}


def call(name, **k):
    return {"tool_calls": [{"name": name, "arguments": k}]}


def sh(c):
    return call("bash", command=c)


ADD, RENAME = call("write", path="x_test.go", content=BAD), sh("sed -i 's/TestXStops/TestX_Stops/; s/gate/xGate/' x_test.go")


class Run:
    def __init__(self, *turns, args=(), env=None, files=None, start=None, during=None, repo=False, server=(), d=None):
        self.d = d or tempfile.mkdtemp(dir=T.name)
        self.p = f"{self.d}/p"
        os.makedirs(self.p, exist_ok=True)
        for name, text in (files or {}).items():
            os.makedirs(os.path.dirname(f"{self.p}/{name}"), exist_ok=True)
            open(f"{self.p}/{name}", "w").write(text)
        if repo:
            subprocess.run(["git", "init", "-q", self.p], check=True)
        json.dump(turns, open(f"{self.d}/script.json", "w"))
        self.log = f"{self.d}/requests"
        open(self.log, "w").close()
        srv = subprocess.Popen([sys.executable, f"{HERE}/fake_sse.py", f"{self.d}/script.json", "--log", self.log, *server], stdout=subprocess.PIPE, text=True)
        e = {x: v for x, v in os.environ.items() if not x.startswith("AWL_")}
        e.update(AWL_URL=f"http://127.0.0.1:{srv.stdout.readline().strip()}", XDG_CONFIG_HOME="/nonexistent", HOME=self.d, AWL_AGY="off",
                 XDG_STATE_HOME=f"{self.d}/state", AWL_SANDBOX="off", AWL_MODE="auto")
        e = {k: v for k, v in {**e, **(env or {})}.items() if v is not None}
        try:
            if start:
                start(self, e)
            else:
                self.awl = subprocess.Popen([AWL, *args, "-p", "go"], cwd=self.p, env=e, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                if during:
                    during(self)
                self.out, self.err = self.awl.communicate(timeout=60)
                self.rc = self.awl.returncode
        finally:
            srv.kill()
            srv.wait()
            srv.stdout.close()
        self.sent = [json.loads(x)["messages"] for x in open(self.log)]

    def asks(self, i=-1):
        return [m["content"] for m in self.sent[i] if m["role"] == "user" and ASK in str(m["content"])]


def same(a, b):
    assert a == b, f"{a!r}\n  is not {b!r}"


def silent(*turns, **k):
    """The run ends with its first answer, printed once, and nothing was asked."""
    r = Run(*turns, FIRST, NEVER, **k)
    same((r.out, r.rc, len(r.sent), r.asks()), ("first answer\n", 0, len(turns) + 1, []))
    return r


def asked_once():
    """A run that adds x_test.go gets the message, word for word, once; the answer after it is the only one on stdout."""
    r = Run(ADD, FIRST, RENAME, LAST, NEVER)
    same(r.sent[2][-2:], [{"role": "assistant", "content": "first answer"}, {"role": "user", "content": ASK + "\n- x_test.go: TestXStops, gate" + END}])
    same((r.sent[2][:-2], r.sent[3][:len(r.sent[2])]), (r.sent[1], r.sent[2]))
    same((r.out, r.rc, len(r.sent), len(r.asks())), ("last answer\n", 0, 4, 1))
    assert "first answer" in r.err, r.err
    r = Run(ADD, FIRST, LAST, NEVER)
    same((r.out, r.rc, len(r.sent), len(r.asks())), ("last answer\n", 0, 3, 1))


def by_command():
    """Files a command made count, in folders too, one line for each; an old file beside them and those Go does not build are left out."""
    make = sh("mkdir -p a/b testdata _old .hid; cp old_test.go a/b/retry_queue_test.go; cp old_test.go a/fine_test.go; cp old_test.go testdata/z_test.go; cp old_test.go _old/z_test.go; cp old_test.go .hid/z_test.go; echo >a/b/none_test.go")
    r = Run(make, FIRST, LAST, NEVER, files={"old_test.go": BAD})
    same(r.asks(), [ASK + "\n- a/b/retry_queue_test.go: TestXStops, gate\n- a/fine_test.go: TestXStops, gate" + END])


def fine_names():
    """Names that are the usual ones already: silent."""
    silent(call("write", path="x_test.go", content=FINE))
    silent(call("write", path="x.go", content=BAD))


def was_there():
    """A file that was in the project is not a new one: edited, written again, replaced, removed and made again, or moved."""
    old = {"x_test.go": FINE}
    silent(call("edit", path="x_test.go", old_string="TestX_Stops", new_string="TestXStops"), files=old)
    silent(sh(f"cat >n <<'E'\n{BAD}E\nmv n x_test.go"), files=old)
    silent(sh("mv x_test.go n; rm n"), sh(f"cat >x_test.go <<'E'\n{BAD}E"), files=old)
    silent(sh("mkdir a; mv x_test.go a/y_test.go"), files={"x_test.go": BAD})


def outside():
    """A file outside the project, or in another repository inside it, is not the project's."""
    r = silent(sh(f"cat >../x_test.go <<'E'\n{BAD}E"))
    assert os.path.exists(f"{r.d}/x_test.go")
    r = silent(sh(f"mkdir -p dep/.git; cat >dep/x_test.go <<'E'\n{BAD}E"))
    assert os.path.exists(f"{r.p}/dep/x_test.go")


def ignored():
    """Files git ignores, such as a module cache in the project, are left out, and the run's own file beside them is not."""
    cache = sh(f"mkdir -p cache/m; cat >cache/m/x_test.go <<'E'\n{BAD}E")
    for box in "off", None:
        repo = {"files": {".gitignore": "cache/\n"}, "repo": True, "env": {"AWL_SANDBOX": box}}
        r = silent(cache, **repo)
        assert os.path.exists(f"{r.p}/cache/m/x_test.go")
        r = Run(cache, ADD, FIRST, RENAME, LAST, NEVER, **repo)
        same((r.asks(), r.out), ([ASK + "\n- x_test.go: TestXStops, gate" + END], "last answer\n"))


def subagent():
    """A subagent is not asked, though a new test file comes while it works; the run it belongs to is, for the same file."""
    def add(r):
        while sum(1 for _ in open(r.log)) < 3 and r.awl.poll() is None:
            time.sleep(0.02)
        open(f"{r.p}/new", "w").write(BAD)
        os.rename(f"{r.p}/new", f"{r.p}/x_test.go")

    wait = sh("for i in $(seq 200); do [ -s x_test.go ] && break; sleep 0.02; done; ls")
    r = Run(call("agent", prompt="LOOK"), {"for": "LOOK", **sh("true")}, {"for": "LOOK", **wait}, {"for": "LOOK", "content": "child done"}, FIRST, LAST, NEVER,
            env={"AWL_SANDBOX": None}, during=add)
    child = [m for m in r.sent if any(x["role"] == "user" and str(x["content"]).endswith("LOOK") for x in m)]
    assert len(child) == 3 and "x_test.go" in child[-1][-1]["content"], [m[-1] for m in child]
    same((ASK in json.dumps(child), r.out, len(r.asks())), (False, "last answer\n", 1))


def with_a_person():
    """A session with a person, or a background agent, which a person can answer, is not asked."""
    def session(r, e):
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(r.p)
            os.execve(AWL, [AWL], {**e, "TERM": "xterm-256color"})
        said, typed, end = b"", False, time.time() + 40
        while b"first answer" not in said and time.time() < end:
            if select.select([fd], [], [], 0.1)[0]:
                said += os.read(fd, 65536)
            elif said and not typed:
                os.write(fd, b"go\r")
                typed = True
        quiet = time.time() + 1
        while time.time() < quiet:
            if select.select([fd], [], [], 0.1)[0]:
                os.read(fd, 65536)
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
        os.close(fd)

    def background(r, e):
        subprocess.run([AWL, "--bg", "-p", "go"], cwd=r.p, env=e, stdin=subprocess.DEVNULL, capture_output=True, timeout=60)

    for start in session, background:
        r = Run(ADD, FIRST, NEVER, start=start)
        same((len(r.sent), r.asks(), os.path.exists(f"{r.p}/x_test.go")), (2, [], True))


def json_output():
    """--output-format json has the last answer alone, and the session says that awl asked."""
    r = Run(ADD, FIRST, RENAME, LAST, NEVER, args=("--output-format", "json"))
    j = json.loads(r.out)
    same((j["response"], j["status"], len(r.asks())), ("last answer", "SUCCESS", 1))
    s = [json.loads(x) for x in open(j["conversation_id"])]
    at = [i for i, m in enumerate(s) if m.get("role") == "user" and m["content"] == r.asks()[0]]
    same((len(at), s[at[0] - 1]["by"]), (1, "awl"))


def answer_stands():
    """No reply to the message, or none after the renaming: the answer from before is printed, once."""
    for more in ({"content": ""},), ({"status": 400, "content": "boom"},), (RENAME, {"content": ""}):
        for how in "text", "json":
            r = Run(ADD, FIRST, *more, args=("--output-format", how), env={"AWL_RETRIES": "0"})
            same((r.out if how == "text" else json.loads(r.out)["response"] + "\n", len(r.asks())), ("first answer\n", 1))


def no_room():
    """Near the step limit, the deadline or the token budget nothing is asked."""
    silent(ADD, env={"AWL_MAX_STEPS": "4"})
    silent(ADD, {**sh("true"), "delay": 6.6}, env={"AWL_DEADLINE": "9"})
    silent({**ADD, "usage": {"prompt_tokens": 5000, "completion_tokens": 130000}}, env={"AWL_BUDGET_TOKENS": "160000"})


def no_snapshot():
    """A project awl cannot look through: the run ends as it would have."""
    deep = "/".join(["d"] * 100)
    silent(ADD, files={f"{deep}/x.txt": ""})
    silent(sh(f"mkdir -p {deep}"), ADD)


def broken_off():
    """No whole reply to the message (cut off, only thoughts, stuck, or a call written as text): the answer from before stands."""
    stuck = {"content": ("The empty case " + "was left out, so I look at it once more now, with each kind of input that the task names, " * 3) * 30}
    as_text = {"content": 'Let me look.\n<tool_call>{"name": "bash", "arguments": {"command": "ls"}}</tool_call>'}
    boom = {"status": 400, "content": "boom"}
    for replies in [{"content": "I looked at " * 40, "cut": 6}], [{"reasoning": "hm, that case", "finish": "length"}, boom], [stuck] * 3, [as_text] * 3:
        for how in "text", "json":
            r = Run(ADD, FIRST, *replies, args=("--output-format", how), env={"AWL_RETRIES": "0"})
            same((r.rc, r.out if how == "text" else json.loads(r.out)["response"] + "\n", len(r.asks(2))), (0, "first answer\n", 1))


def only_a_list():
    """A todo call after the message is no work: when nothing comes after it, the answer from before stands and the run is done."""
    todo = call("todo", items=[{"text": "rename", "status": "done"}])
    for then in [{"content": ""}] * 3, [{"status": 400, "content": "no"}]:
        r = Run(ADD, FIRST, todo, *then, args=("--output-format", "json"))
        j = json.loads(r.out)
        same((r.rc, j["status"], j["response"]), (0, "SUCCESS", "first answer"))


def works_on():
    """Once the model works again a failure is one, with the last whole answer printed, and the step limit or the deadline brings the report."""
    no, steps = {"status": 400, "content": "no"}, {"AWL_MAX_STEPS": "5"}
    r = Run(ADD, FIRST, RENAME, no)
    same((r.rc, r.out), (1, "first answer\n"))
    r = Run(ADD, FIRST, RENAME, sh("true"), sh("ls"), {"content": ""}, env=steps)
    same((r.rc, r.out), (1, "first answer\n"))
    r = Run(ADD, FIRST, RENAME, sh("true"), sh("ls"), {"content": "Report."}, env=steps)
    same((r.rc, r.out), (1, "Report.\n"))
    job = call("bash", command="sleep 0.3", background=True)
    r = Run(ADD, FIRST, job, {"content": "waiting"}, no)
    same((r.rc, len(r.sent)), (1, 5))
    busy = {"status": 429, "content": "busy", "headers": {"Retry-After": "20"}}
    r = Run(ADD, FIRST, RENAME, busy, {"content": "Report."}, env={"AWL_DEADLINE": "15"}, args=("--output-format", "json"))
    same((r.rc, json.loads(r.out)["response"]), (1, "Report."))


def in_time():
    """The message does not outlast AWL_DEADLINE: at the stop point the answer from before stands."""
    for late in {"content": "Late.", "delay": 30}, {"reasoning": "word after word " * 40, "content": "Late.", "pace": 0.3}:
        t = time.time()
        r = Run(ADD, FIRST, late, env={"AWL_DEADLINE": "5"})
        took = time.time() - t
        same((r.rc, r.out, took < 9), (0, "first answer\n", True))


def interrupted():
    """Ctrl-C at the message: the answer from before is printed. A run stopped or failed before its first answer is not asked."""
    def stop(n):
        def during(r):
            end = time.time() + 20
            while sum(1 for _ in open(r.log)) < n and time.time() < end:
                time.sleep(0.02)
            r.awl.send_signal(signal.SIGINT)
        return during
    r = Run(ADD, FIRST, {"content": "x", "delay": 30}, during=stop(3))
    same((r.rc, r.out), (130, "first answer\n"))
    r = Run(ADD, {"content": "x", "delay": 30}, NEVER, during=stop(2))
    same((r.rc, r.out, len(r.sent), r.asks()), (130, "", 2, []))
    r = Run(ADD, {"status": 400, "content": "boom"}, NEVER)
    same((r.rc, r.out, len(r.sent), r.asks()), (1, "", 2, []))


def reset_after():
    """A context reset right after the message brings it back with the answer it is about; one later does not ask again."""
    small = ("--ctx", "40000", "--window", "40000")
    long = " ".join(f"Number {i} of the list goes to the end of it." for i in range(1900))
    r = Run(ADD, sh("seq 1 2600"), sh("seq 2 2600"), {**FIRST, "reasoning": long}, RENAME, LAST, NEVER, server=small)
    back = r.asks(5)
    assert "context reset" in r.err and len(r.sent[5]) < len(r.sent[4]), (r.err[-600:], [len(m) for m in r.sent])
    assert len(back) == 1 and back[0] == r.sent[5][-1]["content"] and "first answer" in back[0] and "x_test.go: TestXStops, gate" in back[0], r.sent[5][-1]
    same((r.out, r.err.count("asked the model once")), ("last answer\n", 1))
    r = Run(ADD, FIRST, *(sh(f"seq {i} 2600") for i in range(1, 8)), LAST, NEVER, server=small)
    assert "context reset" in r.err, r.err[-600:]
    same((r.out, len(r.sent), r.err.count("asked the model once")), ("last answer\n", 10, 1))


def on_stdout():
    """Text beside a tool call is on stdout as always; the answer put off, and what a lost connection left of a reply, are not."""
    r = Run({"content": "I start with the file.", **ADD}, FIRST, {"content": "I look again.", **RENAME}, LAST)
    same(r.out, "I start with the file.\nI look again.\nlast answer\n")
    assert "first answer\n" in r.err and "last answer" not in r.err, r.err
    r = Run(ADD, {"content": "The work is done and everything ", "cut": 6}, FIRST, LAST)
    same((r.rc, r.out), (0, "last answer\n"))


def gone_on_with():
    """awl -c: a file that an earlier run added is not this run's; one of its own is."""
    a = Run(ADD, FIRST, LAST, NEVER)
    b = Run(sh("true"), FIRST, NEVER, args=("-c",), d=a.d)
    same((b.out, len(b.sent)), ("first answer\n", 2))
    c = Run(call("write", path="y_test.go", content=BAD), FIRST, LAST, NEVER, args=("-c",), d=a.d)
    same((c.out, len(c.sent), c.asks()[-1]), ("last answer\n", 3, ASK + "\n- y_test.go: TestXStops, gate" + END))


CHECKS = [asked_once, by_command, fine_names, was_there, outside, ignored, subagent, with_a_person, json_output, answer_stands, no_room, no_snapshot, broken_off, only_a_list, works_on, in_time, interrupted, reset_after, on_stdout, gone_on_with]


def run(f):
    try:
        f()
        return f"ok   {f.__name__}: {f.__doc__.splitlines()[0]}"
    except Exception as e:  # noqa: BLE001 - every check reports
        return f"FAIL {f.__name__}: {type(e).__name__}: {str(e)[:1500]}"


with ThreadPoolExecutor(4) as pool:
    said = list(pool.map(run, [f for f in CHECKS if ONLY in f.__name__]))
print("\n".join(said))
sys.exit(any(x.startswith("FAIL") for x in said) or not said)
