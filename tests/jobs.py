#!/usr/bin/env python3
"""awl -p without a sandbox (AWL_SANDBOX=off): what it stops at its end, and what it says goes on (#232).
Usage: tests/jobs.py [path/to/awl] [part of a check's name]"""
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
AWL = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/awl")
ONLY = sys.argv[2] if len(sys.argv) > 2 else ""
T = tempfile.TemporaryDirectory(prefix="awl-jobs.")
W = T.name
FAIL = {"status": 400, "content": "no"}
# s.py NAME: a server that notes each SIGTERM and takes 0.3 s to stop; `deaf` never does. It ends by itself after $S s (60)
open(f"{W}/s.py", "w").write("""import os, signal, sys, time
name, how = (sys.argv + [""])[1:3]
def term(*a):
    open(name + ".term", "a").write("t")
    if how != "deaf": signal.setitimer(signal.ITIMER_REAL, 0.3)
def end(*a):
    open(name + ".clean", "w").close()
    os._exit(0)
signal.signal(signal.SIGALRM, end)
signal.signal(signal.SIGTERM, term)
signal.alarm(int(os.environ.get("S", 60)))
open(name + ".tmp", "w").write(str(os.getpid()))
os.rename(name + ".tmp", name)
while True: time.sleep(60)
""")


def bash(command, **k):
    return {"tool_calls": [{"name": "bash", "arguments": {"command": command, **k}}]}


def up(*names):
    """A command that returns once these servers run."""
    return bash("for i in $(seq 200); do " + " && ".join(f"[ -e {n} ]" for n in names) + " && break; sleep 0.05; done; echo up")


def alive(pid):
    try:
        return open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[0] not in "ZX"
    except OSError:
        return False


def gone(pid, wait=2.0):
    end = time.time() + wait
    while alive(pid) and time.time() < end:
        time.sleep(0.02)
    return not alive(pid)


class Run:
    def __init__(self, *turns, interrupt="", during=None, env=None, stdout=subprocess.PIPE, args=(), **k):
        self.d = tempfile.mkdtemp(dir=W)
        json.dump(turns, open(f"{self.d}/script.json", "w"))
        srv = subprocess.Popen([sys.executable, f"{HERE}/fake_sse.py", f"{self.d}/script.json", "--log", f"{self.d}/log"], stdout=subprocess.PIPE, text=True)
        e = {x: v for x, v in os.environ.items() if not x.startswith("AWL_")}
        e.update(AWL_URL=f"http://127.0.0.1:{srv.stdout.readline().strip()}", XDG_STATE_HOME=f"{self.d}/state", XDG_CONFIG_HOME="/nonexistent",
                 HOME=self.d, AWL_AGY="off", AWL_SANDBOX="off", AWL_DEADLINE="14")
        e.update(env or {})
        try:
            p = subprocess.Popen([AWL, "-p", "go", *args], cwd=self.d, env=e, stdin=subprocess.DEVNULL, stdout=stdout, stderr=subprocess.PIPE, text=True, **k)
            if interrupt or during:
                self.pid(interrupt or "up")
                if during:
                    during(self, p.pid)
                if interrupt:
                    time.sleep(0.3)
                    p.send_signal(signal.SIGINT)
            self.out, self.err = p.communicate(timeout=120)
            self.rc = p.returncode
        finally:
            srv.kill()
            srv.wait()

    def pid(self, name):
        end = time.time() + 20
        while not os.path.exists(f"{self.d}/{name}") and time.time() < end:
            time.sleep(0.02)
        return int(open(f"{self.d}/{name}").read() or 0)

    def terms(self, name):
        return len(open(f"{self.d}/{name}.term").read()) if os.path.exists(f"{self.d}/{name}.term") else 0

    def results(self):
        return [m["content"] for m in [json.loads(x) for x in open(f"{self.d}/log")][-1]["messages"] if m["role"] == "tool"]

    def asked(self):
        """The messages of each request."""
        return [json.loads(x)["messages"] for x in open(f"{self.d}/log")]

    def names(self):
        """(job, pid, command that stops it) of each line about a job that goes on."""
        return re.findall(r"background job (\d+) \(.*\) goes on without awl: pid (\d+), output in \S+\. Stop it with: (kill -- [-\d ]+)", self.err)


S = f"{sys.executable} {W}/s.py"
checks = []


def check(name):
    return lambda f: checks.append((name, f))


def stopped(r, *names, rc=1):
    """Each server is gone, after one SIGTERM and with the time to stop."""
    assert r.rc == rc, f"exit {r.rc}"
    for n in names:
        assert gone(r.pid(n), 0.3), f"{n} is still there"
        assert r.terms(n) == 1 and os.path.exists(f"{r.d}/{n}.clean"), f"{n}: SIGTERM {r.terms(n)} times, clean stop: {os.path.exists(f'{r.d}/{n}.clean')}"


for how, k in ("background: true", {"background": True}), ("past its timeout", {"timeout": 1}):
    def own(k=k):
        stopped(Run(bash(f"setsid {S} own & {S} same & sleep 90", **k), up("own", "same"), FAIL), "own", "same")
    checks.append((f"a run that fails stops a job's server in a session of its own ({how})", own))


@check("a run that fails stops what a background command left in a session of its own when it ended")
def ended():
    r = Run(bash(f"setsid {S} own & echo started", background=True), up("own"), bash("sleep 0.5"), FAIL)
    stopped(r, "own")
    assert any("exited with code 0" in x for x in r.results()), r.results()


@check("a run whose answer stdout did not take has failed, and stops its jobs")
def unsent():
    with open("/dev/full", "w") as full:
        stopped(Run(bash(f"{S} amp & setsid {S} own & echo x"), up("amp", "own"), {"content": "kept"}, stdout=full), "amp", "own")


@check("Ctrl-C stops what the running command started in a session of its own")
def cancelled():
    stopped(Run(bash(f"setsid {S} own & sleep 60"), {"content": "x"}, interrupt="own"), "own", rc=130)


@check("a run that fails sends SIGTERM once to what a command left with &")
def once():
    stopped(Run(bash(f"{S} amp & setsid {S} own & {S} two & echo x"), up("amp", "own", "two"), FAIL), "amp", "own", "two")


@check("what ignores SIGTERM gets it once, then SIGKILL")
def deaf():
    r = Run(bash(f"{S} amp deaf & setsid {S} own deaf & echo x"), up("amp", "own"), bash(f"setsid {S} job deaf & sleep 90", background=True), up("job"), FAIL)
    for n in "amp", "own", "job":
        assert gone(r.pid(n), 0.3) and r.terms(n) == 1 and not os.path.exists(f"{r.d}/{n}.clean"), f"{n}: gone {not alive(r.pid(n))}, SIGTERM {r.terms(n)} times"


@check("120 writers, each in a session of its own and deaf to SIGTERM, are all stopped")
def many():
    r = Run(bash("for i in $(seq 120); do setsid bash -c 'trap \"\" TERM; echo $$ >w'$i'; for i in $(seq 60); do sleep 1; done' & done; echo x"), up(*[f"w{i}" for i in range(1, 121)]), FAIL)
    left = [i for i in range(1, 121) if not gone(r.pid(f"w{i}"), 0.3)]
    assert not left, f"{len(left)} left"


@check("a job in two sessions that goes on: the command awl names stops both")
def two():
    r = Run(bash(f"setsid {S} a & setsid {S} b & {S} c & echo x"), up("a", "b", "c"), bash(f"setsid {S} d & {S} e", background=True), up("d", "e"), {"content": "kept"})
    assert r.rc == 0 and all(alive(r.pid(n)) for n in "abcde"), r.err[-300:]
    said = r.names()
    assert len(said) == 2, r.err[-600:]
    for (_, pid, stop), names in zip(said, ("abc", "de")):
        assert alive(int(pid)), pid
        subprocess.run(["bash", "-c", stop], check=True)
        assert all(gone(r.pid(n)) and r.terms(n) == 1 for n in names), (stop, [(n, alive(r.pid(n)), r.terms(n)) for n in names])


@check("a job that holds its output by another descriptor alone is told, with no command to stop it")
def third():
    r = Run(bash(f"setsid {S} own 3>&1 >/dev/null 2>&1 & echo x"), up("own"), {"content": "kept"})
    try:
        assert r.rc == 0 and re.search(r"background job 1 \(.*\) goes on without awl, output in \S+\. awl does not know its pid", r.err), r.err[-400:]
    finally:
        os.kill(r.pid("own"), signal.SIGKILL)


@check("what awl did not start stays: the caller's pipeline, a program with a job's log open, another awl's job")
def others():
    other = Run(bash(f"{S} kept & echo x"), up("kept"), {"content": "kept"})
    mine = []

    def during(r, pid):
        log = re.search(r"output goes to (\S+)\. ", r.results()[0]).group(1)
        for how in "r", "a":
            f = open(log, how)
            mine.append(subprocess.Popen(["sleep", "60"], stdin=f if how == "r" else subprocess.DEVNULL, stdout=f if how == "a" else subprocess.DEVNULL, start_new_session=True))
        mine.append(subprocess.Popen(["sleep", "60"], stdout=subprocess.DEVNULL, process_group=os.getpgid(pid)))
    try:
        r = Run(bash(f"setsid {S} own & sleep 90", background=True), up("own"), bash("touch up; sleep 2"), FAIL, during=during, process_group=0)
        stopped(r, "own")
        assert alive(other.pid("kept")) and other.terms("kept") == 0, "another awl's job was stopped"
        assert [p.poll() for p in mine] == [None] * 3, [p.poll() for p in mine]
    finally:
        for p in mine:
            p.kill()
            p.wait()
        os.kill(other.pid("kept"), signal.SIGKILL)


@check("commands do not get a descriptor awl's caller gave it, as docs/embedding.md says")
def inherited():
    with open(f"{W}/s.py") as f:
        r = Run(bash(f"ls /proc/self/fd | tr '\\n' ' '; [ -e /proc/self/fd/{f.fileno()} ] && echo given"), {"content": "x"}, pass_fds=[f.fileno()])
    assert r.rc == 0 and "given" not in r.results()[0], r.results()


EMPTY = {"content": " \n"}
LONG = {"AWL_DEADLINE": "0"}


@check("an empty reply beside a server is no answer: awl waits 30 s, asks again, and the task goes on (#297)")
def empty_server():
    t0 = time.time()
    r = Run(bash(f"{S} srv", background=True), up("srv"), {"reasoning": "it runs", "content": ""}, bash("kill $(cat srv); echo rest >rest"), {"content": "all done"}, env=LONG)
    assert r.rc == 0 and r.out.strip().endswith("all done") and os.path.exists(f"{r.d}/rest"), (r.rc, r.out, r.err[-500:])
    a = r.asked()
    assert a[3] == a[2] and time.time() - t0 > 30, (len(a), time.time() - t0)


@check("three empty replies in a row beside a server: the run fails after three requests, and the server is stopped (#297)")
def empty_three():
    r = Run(bash(f"S=150 {S} srv", background=True), up("srv"), EMPTY, env=LONG, args=("--output-format", "json"))
    stopped(r, "srv")
    j = json.loads(r.out)
    assert r.rc == 1 and j["status"] == "ERROR" and not j["response"] and len(r.asked()) == 5, (j, len(r.asked()))
    assert "no text and no tool call in 3 replies in a row" in r.err, r.err[-500:]


@check("empty replies beside a job that ends: its end wakes the model each time, and no request is sent before it")
def empty_wakes():
    r = Run(*[t for i in range(4) for t in (bash("sleep 1.5", background=True), EMPTY)], {"content": "built"})
    assert r.rc == 0 and r.out.strip() == "built" and "asking again" not in r.err, (r.rc, r.out, r.err[-500:])
    a = r.asked()
    assert len(a) == 9 and all("exited with code 0" in m[-1]["content"] for m in a[2::2]), [m[-1] for m in a]


@check("an empty reply beside a job at AWL_DEADLINE's stop point: the final report is asked for (#297)")
def empty_deadline():
    r = Run(bash(f"{S} srv", background=True), up("srv"), EMPTY, {"content": "the report"}, env={"AWL_DEADLINE": "5"})
    a = r.asked()
    assert r.out.strip() == "the report" and "deadline is near" in a[-1][-1]["content"], (r.rc, r.out, r.err[-500:])


@check("Ctrl-C ends the wait of an empty reply")
def empty_cancel():
    r = Run(bash(f"{S} srv", background=True), EMPTY, interrupt="srv", env=LONG)
    stopped(r, "srv", rc=130)
    assert "waiting for 1 background job" in r.err, r.err[-500:]


def one(c):
    try:
        c[1]()
        return f"ok   {c[0]}"
    except Exception as e:
        return f"FAIL {c[0]}: {type(e).__name__}: {str(e)[:700]}"


with ThreadPoolExecutor(6) as ex:
    said = list(ex.map(one, [c for c in checks if ONLY in c[0]]))
print("\n".join(said))
sys.exit(any(x.startswith("FAIL") for x in said))
