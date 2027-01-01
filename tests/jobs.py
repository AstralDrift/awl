#!/usr/bin/env python3
"""awl -p without a sandbox (AWL_SANDBOX=off): what it stops at its end, and what it says goes on (#232).
Usage: tests/jobs.py [path/to/awl] [part of a check's name]"""
import fcntl
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, HTTPServer

import budget

HERE = os.path.dirname(os.path.abspath(__file__))
AWL = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/awl")
ONLY = sys.argv[2] if len(sys.argv) > 2 else ""
T = tempfile.TemporaryDirectory(prefix="awl-jobs.")
W = T.name
FAIL = {"status": 400, "content": "no"}
BRIEF = {"AWL_DEADLINE": "7"}  # a run that ends beside a job in the background waits for it until near its deadline
# s.py NAME: a server that notes each SIGTERM and takes 0.3 s to stop; `deaf` never does. SIGUSR1: it prints more than a
# pipe holds, then says so in a file. It ends by itself after $S s (60)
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
def talk(*a):
    print("served " + "x" * 200000, flush=True)
    open(name + ".said", "w").close()
signal.signal(signal.SIGUSR1, talk)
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


def talks(r, *names):
    """Each server goes on after it has printed more than a pipe holds."""
    for n in names:
        if os.path.exists(f"{r.d}/{n}.said"):
            os.unlink(f"{r.d}/{n}.said")
        os.kill(r.pid(n), signal.SIGUSR1)
    for n in names:
        end = time.time() + 5
        while not os.path.exists(f"{r.d}/{n}.said") and alive(r.pid(n)) and time.time() < end:
            time.sleep(0.02)
        assert os.path.exists(f"{r.d}/{n}.said") and alive(r.pid(n)), f"{n} ended at its next output"


def awls(d):
    """What a user would take for awl, by its name or its command line, of the processes in this run's folder."""
    out = []
    for p in filter(str.isdigit, os.listdir("/proc")):
        try:
            if os.readlink(f"/proc/{p}/cwd") == d:
                name, args = open(f"/proc/{p}/comm").read(), open(f"/proc/{p}/cmdline").read()
                if "awl" in name or "awl" in args.replace(W, ""):
                    out.append((int(p), name, args))
        except OSError:
            continue
    return out


def copiers(d):
    """The processes that copy a job's output to its log, in this run's folder."""
    out = []
    for p in filter(str.isdigit, os.listdir("/proc")):
        try:
            if open(f"/proc/{p}/comm").read() == "joblog\n" and os.readlink(f"/proc/{p}/cwd") == d:
                out.append(p)
        except OSError:  # it ended, or is another user's
            continue
    return out


def kill(r, *names):
    for n in names:
        if alive(r.pid(n)):
            os.kill(r.pid(n), signal.SIGKILL)


class Run:
    def __init__(self, *turns, interrupt="", during=None, env=None, stdout=subprocess.PIPE, wrap=(), args=(), **k):
        self.d = tempfile.mkdtemp(dir=W)
        json.dump(turns, open(f"{self.d}/script.json", "w"))
        srv = subprocess.Popen([sys.executable, f"{HERE}/fake_sse.py", f"{self.d}/script.json", "--log", f"{self.d}/log"], stdout=subprocess.PIPE, text=True)
        e = {x: v for x, v in os.environ.items() if not x.startswith("AWL_")}
        e.update(AWL_URL=f"http://127.0.0.1:{srv.stdout.readline().strip()}", XDG_CONFIG_HOME="/nonexistent",
                 HOME=self.d, AWL_AGY="off", **{"XDG_STATE_HOME": f"{self.d}/state", "AWL_SANDBOX": "off", "AWL_MODE": "auto", "AWL_DEADLINE": "14", **(env or {})})
        try:
            p = subprocess.Popen([*wrap, AWL, "-p", "go", *args], cwd=self.d, env=e, stdin=subprocess.DEVNULL, stdout=stdout, stderr=subprocess.PIPE, text=True, **k)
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


# `timeout` makes a process group of its own; with a command after it bash stays its parent
BEATS = "cd . && timeout 600 bash -c 'trap \"touch clean; exit\" TERM; touch up; while :; do echo x >>beats; sleep 0.05; done' ${PWD##*/}; echo end"
STOP = r"""eval "$(grep -o 'top it with: [a-z]* -[-s] -*[0-9][0-9, -]*\|top it with: for s in .*/dev/null\|top it with: kill [0-9][0-9]*' log | tail -1 | cut -d: -f2)"; sleep 0.5; a=$(wc -c <beats); sleep 0.5; echo "beats $(($(wc -c <beats) - a))" """


def beating(r):
    """The process that writes this run's beats, if it is still there after a second."""
    end = time.time() + 1
    while left := subprocess.run(["pgrep", "-f", f">>beats; .* {os.path.basename(r.d)}$"], capture_output=True, text=True).stdout.split():
        if time.time() > end:
            break
        time.sleep(0.02)
    return left


for box in "off", "on":
    def whole(box=box):
        for k in {"background": True}, {"timeout": 1}:
            for last in [bash(STOP)], []:  # the command awl names, else the end of the run
                r = Run(bash(BEATS, **k), up("up"), *last, FAIL, env={"AWL_SANDBOX": box})
                if box == "on" and re.match(r"not run: .*(the sandbox did not start|bwrap is missing)", r.results()[0]):
                    return
                said = r.results()
                assert not last or "beats 0\n" in said[2], (k, said[0], said[2])
                assert not beating(r) and os.path.exists(f"{r.d}/clean"), (k, "the end of the run", bool(last), os.path.exists(f"{r.d}/clean"))
                assert r.rc == 1 and re.search(r"top it with: pkill -s \d+$", budget.strip(said[0]).rstrip("]")), (k, r.rc, said[0])
        seen = []
        r = Run(bash(BEATS), {"content": "x"}, interrupt="up", during=lambda r, pid: seen.extend(beating(r)), env={"AWL_SANDBOX": box})
        assert r.rc == 130 and seen and not beating(r), (r.rc, seen, "goes on after Ctrl-C")
    checks.append((f"a command with `timeout` in it is stopped whole: by the command awl names, the run's end and Ctrl-C (sandbox {box})", whole))


for box in "off", "on":
    def ends_in_setsid(box=box):
        env = {"AWL_SANDBOX": box}
        ends = "setsid bash -c 'sleep 0.3; echo late; exit 7'", "true; setsid bash -c 'sleep 0.3; echo late; exit 7' # why", "setsid bash -c 'kill -SEGV $$'", f"{sys.executable} -c 'import os; os.setsid(); print(5)'"
        said = Run(*[bash(c) for c in ends], {"content": "x"}, env=env).results()
        said = [budget.strip(x) for x in said]
        if box == "on" and re.match(r"not run: .*(the sandbox did not start|bwrap is missing)", said[0]):
            print("skip setsid PROG in the sandbox: bwrap does not start here")
            return
        r = Run(bash("sleep 50 & trap 'kill -- -$$' EXIT; echo hi # no setsid"), {"content": "x"}, env=env)
        assert r.results()[0].startswith("hi\n\n[exit 143]"), (r.results(), "a command that stops its own group")
        assert said == ["late\n\n[exit 7]"] * 2 + ["\n[exit 139]", "5"], said
        beats = BEATS.replace("timeout 600", "setsid").replace("; echo end", "")
        for k in {"background": True}, {"timeout": 1}:
            for last in [bash(STOP)], []:
                r = Run(bash(beats, **k), up("up"), *last, FAIL, env=env)
                said = r.results()
                assert not last or "beats 0\n" in said[2] and "[exit" not in said[2], (k, said[0], said[2])
                assert r.rc == 1 and not beating(r) and os.path.exists(f"{r.d}/clean"), (k, "the end of the run", bool(last), r.rc, os.path.exists(f"{r.d}/clean"))
        seen = []
        r = Run(bash(beats), {"content": "x"}, interrupt="up", during=lambda r, pid: seen.extend(beating(r)), env=env)
        assert r.rc == 130 and seen and not beating(r), (r.rc, seen, "goes on after Ctrl-C")
        for k in {"background": True}, {"timeout": 1}:
            r = Run(bash(f"{beats} >out.txt 2>&1", **k), up("up"), bash(STOP), FAIL, env=env)
            for pid in beating(r):
                os.kill(int(pid), signal.SIGKILL)
            assert re.search(r"top it with: .*what setsid started can be in a session of its own, which this does not reach", r.results()[0]), r.results()
        r = Run(bash(f"{beats} >/dev/null 2>&1 & sleep 90", background=True), up("up"), bash(STOP), FAIL, env=env)
        try:
            assert re.search(r"beats [1-9]", r.results()[2]) and bool(beating(r)) == (box == "off"), (r.results(), "setsid PROG & got away")
        finally:
            for pid in beating(r):
                os.kill(int(pid), signal.SIGKILL)
    checks.append((f"a command that ends with setsid PROG: awl waits for PROG, gives its exit code and stops it; with & it gets away (sandbox {box})", ends_in_setsid))


@check("Ctrl-C on a command: awl names each session that runs on without it, and none that ends with the sandbox")
def names_what_is_left():
    two = f"setsid {S} one >/dev/null 2>&1 & while [ ! -e one ]; do sleep 0.05; done; setsid {S} two >/dev/null 2>&1 & sleep 90"
    r = Run(bash(two), {"content": "x"}, interrupt="two")
    try:
        said = re.search(r"the command was stopped, but pids (\d+) and (\d+), each in a session of its own, still run\n", r.err)
        assert r.rc == 130 and said and {int(x) for x in said.groups()} == {r.pid("one"), r.pid("two")}, (r.rc, r.err)
    finally:
        kill(r, "one", "two")
    if re.match(r"not run: .*(the sandbox did not start|bwrap is missing)", Run(bash("true"), {"content": "x"}, env={"AWL_SANDBOX": "on"}).results()[0]):
        print("skip what a stop leaves in the sandbox: bwrap does not start here")
        return
    r = Run(bash(two), {"content": "x"}, interrupt="two", env={"AWL_SANDBOX": "on"})
    assert r.rc == 130 and "still run" not in r.err, (r.rc, r.err)


for box in "off", "on":
    def without_pkill(box=box):
        path = tempfile.mkdtemp(dir=W)
        for d in "/usr/bin", "/bin":
            for name in os.listdir(d):
                if name not in ("pkill", "pgrep") and not os.path.lexists(f"{path}/{name}"):
                    os.symlink(f"{d}/{name}", f"{path}/{name}")
        for k in {"background": True}, {"timeout": 1}:
            r = Run(bash(f"{S} same & {BEATS}", **k), up("up", "same"), bash(STOP), FAIL, env={"AWL_SANDBOX": box, "PATH": path})
            if box == "on" and re.match(r"not run: .*(the sandbox did not start|bwrap is missing)", r.results()[0]):
                return
            assert "beats 0\n" in r.results()[2] and r.terms("same") == 1, (k, r.results(), "SIGTERMs", r.terms("same"))
    checks.append((f"where there is no pkill, the command awl names stops the whole session, each process with one signal (sandbox {box})", without_pkill))


@check("where the commands have no pkill, or busybox's, which takes one session, awl names a loop over /proc")
def no_pkill():
    each = r"for s in /proc/.* case \$4 in "
    os.mkdir(f"{W}/busy")
    shutil.copy("/bin/true", f"{W}/busy/busybox")
    os.symlink("busybox", f"{W}/busy/pkill")
    for box, path, stop in ("off", "/nonexistent", each + r"(\d+)\|\1\)"), ("on", "/nonexistent", each + r"(\d+)\|\1\)"), ("off", f"{W}/busy", r"pkill -s \d+\b"):
        env = {"AWL_SANDBOX": box, "PATH": path}
        r = Run(bash("/bin/sleep 5", background=True), bash("/bin/sleep 5", timeout=1), bash("/usr/bin/setsid /bin/sleep 5", background=True), FAIL, env=env)
        for x, how in zip(r.results(), (stop, stop, each + r"(\d+)\|(?!\1\))\d+\)")):
            assert re.search("top it with: " + how, x) or box == "on" and x.startswith("not run: "), (box, path, x)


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
    r = Run(bash(f"setsid {S} a & setsid {S} b & {S} c & echo x"), up("a", "b", "c"), bash(f"setsid {S} d & timeout 90 {S} f >/dev/null 2>&1 & {S} e", background=True), up("d", "e", "f"), {"content": "kept"}, env=BRIEF)
    assert r.rc == 0 and all(alive(r.pid(n)) for n in "abcdef"), r.err[-300:]
    said = r.names()
    assert len(said) == 2, r.err[-600:]
    for (_, pid, stop), names in zip(said, ("abc", "def")):
        assert alive(int(pid)), pid
        subprocess.run(["bash", "-c", stop], check=True)
        assert all(gone(r.pid(n)) and (r.terms(n) == 1 or n == "f" and r.terms(n) > 0) for n in names), (stop, [(n, alive(r.pid(n)), r.terms(n)) for n in names])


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
    kept = []
    with open(f"{W}/s.py") as f:
        n = fcntl.fcntl(f, fcntl.F_DUPFD, 100)
    try:
        r = Run(bash(f"[ -e /proc/self/fd/{n} ] && echo given; echo ran; touch up; sleep 1"), {"content": "x"}, pass_fds=[n],
                env={"AWL_KEY_CMD": f"[ -e /proc/$$/fd/{n} ] && touch key-given; touch key-ran; echo token-of-this-test"},
                during=lambda r, pid: kept.append(os.path.exists(f"/proc/{pid}/fd/{n}")))
    finally:
        os.close(n)
    assert r.rc == 0 and "ran" in r.results()[0] and "given" not in r.results()[0], r.results()
    assert kept == [True], "awl itself lost it"
    assert os.path.exists(f"{r.d}/key-ran") and not os.path.exists(f"{r.d}/key-given"), "AWL_KEY_CMD got it"


@check("what 34 finished background commands left running takes no job's place, goes on, and is stopped by a run that fails")
def leftovers():
    left = [f"l{i}" for i in range(34)]
    seen = []

    def during(r, pid):
        talks(r, "two", "last", *left)
        seen.append(r)
    start = [{"name": "bash", "arguments": {"command": f"({S} {n}) &", "background": True}} for n in left]
    r = Run(*[{"tool_calls": start[i:i + 12]} for i in (0, 12, 24)], up(*left), bash("true"), bash(f"{S} two & echo x"), bash(f"setsid {S} last & sleep 60", background=True), up("last", "two"),
            bash("touch up; sleep 2"), FAIL, during=during)
    assert seen and not [x for x in r.results() if "too many" in x], r.results()
    stopped(r, "last", "two", *left)


@check("what 20 commands left running with & goes on after awl's end, each one named")
def held():
    left = [f"l{i}" for i in range(20)]
    r = Run(*[{"tool_calls": [{"name": "bash", "arguments": {"command": f"{S} {n} & echo x"}} for n in some]} for some in (left[:10], left[10:])], up(*left), {"content": "kept"})
    try:
        talks(r, *left)
        assert r.rc == 0 and len(r.names()) == 20, r.err[-600:]
    finally:
        kill(r, *left)


@check("16 jobs run: a 17th is refused, and a command past its timeout goes on")
def full():
    r = Run(*[{"tool_calls": [{"name": "bash", "arguments": {"command": "exec sleep 30", "background": True}}] * n} for n in (12, 5)], bash(f"{S} slow", timeout=1), up("slow"), FAIL)
    said = r.results()
    assert "started" in said[15] and said[16].startswith("too many background jobs (16)") and "still running after 1 s: it continues as background job" in said[17], [x[:200] for x in said[14:]]
    stopped(r, "slow")


GONE = r"still running after 1 s: it continues as background job 1 \(pid \d+\); it closed this output or sent it elsewhere, so /tmp/awl-\S+\.log gets no more of it; stop it with: pkill -s \d+\]"


@check("a command past its timeout that sent its output elsewhere: the result says so, nothing copies it, and it is a job like any other")
def elsewhere():
    copying = []

    def during(r, pid):
        copying.extend(copiers(r.d))
    go = bash(f"echo begun; exec >own.log 2>&1; exec {S} srv", timeout=1)
    r = Run(go, up("srv"), bash("touch up; sleep 1"), {"content": "kept"}, env=BRIEF, during=during)
    try:
        assert re.match(r"begun\n\n\[" + GONE, r.results()[0]) and not copying, (r.results()[0], copying)
        assert r.rc == 0 and len(r.names()) == 1 and alive(r.pid("srv")), r.err[-400:]
        subprocess.run(["bash", "-c", r.names()[0][2]], check=True)
        assert gone(r.pid("srv")) and r.terms("srv") == 1
    finally:
        kill(r, "srv")
    stopped(Run(go, up("srv"), FAIL), "srv")
    for box in "off", "on":
        r = Run(bash("exec >&- 2>&-; sleep 2; exit 3", timeout=1), {"content": "started"}, {"content": "it ended"}, env={"AWL_SANDBOX": box})
        if box == "on" and re.match(r"not run: .*(the sandbox did not start|bwrap is missing)", r.results()[0]):
            continue
        assert re.search(GONE, r.results()[0]) and "exited with code 3; output in /tmp/" in r.asked()[2][-1]["content"] and r.out.strip().endswith("it ended"), (box, r.results(), r.err[-400:])


@check("nothing that goes on after awl's end is called awl, and pkill awl stops none of it")
def no_awl():
    names = "job", "rest", "slow", "amp"
    r = Run(bash(f"{S} job", background=True), bash(f"({S} rest) &", background=True), bash(f"{S} slow", timeout=1), bash(f"{S} amp & echo x"), up(*names), {"content": "kept"}, env=BRIEF)
    try:
        assert r.rc == 0 and len(r.names()) == 4, r.err[-600:]
        assert not awls(r.d), awls(r.d)
        copying = copiers(r.d)
        shown = subprocess.run(["ps", "-o", "args=", "-p", ",".join(copying)], capture_output=True, text=True).stdout.split("\n")
        assert len(copying) == 4 and [x.strip() for x in shown] == ["joblog"] * 4 + [""], shown
        talks(r, *names)
    finally:
        kill(r, *names)


BIG = "echo FIRST LINE; yes 0123456789abcdefghijklmnopqrstuvwxyz | head -c 93000000; echo; sleep 1; echo FINAL RESULT 42"
CUT = b"\n[awl: the middle of this output is left out here; its last 32 MB follow]\n"
SANDBOX = subprocess.run(["bwrap", "--ro-bind", "/", "/", "--unshare-all", "true"], stderr=subprocess.DEVNULL).returncode == 0 if shutil.which("bwrap") else False
if not SANDBOX:
    print("skip jobs in the sandbox: bwrap does not start here")
for how, turn in (("background: true", bash(BIG, background=True)), *[("background: true, sandboxed", bash(BIG, background=True))] * SANDBOX, ("left with &", bash(f"(sleep 0.5; {BIG}) & echo x")),
                  ("past its timeout", bash(BIG, timeout=1)), ("a command that ends", bash(BIG))):
    def big(turn=turn, how=how):
        r = Run(turn, bash("sleep 4; echo x"), bash("true"), {"content": "done"}, env={"AWL_DEADLINE": "30", "AWL_SANDBOX": "on" if "sandboxed" in how else "off"})
        log = re.search(r"(/tmp/awl-\S+?\.log)", r.results()[0]).group(1)
        size = os.stat(log)
        with open(log, "rb") as f:
            got = f.read()
        os.unlink(log)
        want = (b"x\n" if "&" in how else b"") + b"FIRST LINE\n" + (b"0123456789abcdefghijklmnopqrstuvwxyz\n" * 2513514)[:93000000] + b"\nFINAL RESULT 42\n"
        assert got == want[:32 << 20] + CUT + want[-(32 << 20):], (len(got), got[-200:])
        assert size.st_blocks * 512 <= 65 << 20, f"{size.st_blocks * 512} bytes on disk"
        said = "the first and the last 32 MB of the output" if how == "a command that ends" else "its first and last 32 MB; the middle is left out"
        assert any(said in x for x in r.results()), r.results()
    checks.append((f"an output of 93 MB keeps its start and its end in the log, in 64 MB of disk ({how})", big))


@check("while an output over 64 MB goes on, the end of its log says where the newest is")
def growing():
    r = Run(bash(f"{BIG}; sleep 30", background=True), bash("log=/tmp/awl-$PPID-job1.log; for i in $(seq 100); do at=$(tail -n 1 $log | sed -n 's/.*head -c \\([0-9]*\\) .*/\\1/p'); "
            "[ -n \"$at\" ] && [ \"$(head -c $at $log | tail -n 1)\" = 'FINAL RESULT 42' ] && break; sleep 0.05; done; tail -n 1 $log; head -c $at $log | tail -n 1"), FAIL)
    said = r.results()[1]
    assert "until the job ends, its newest output is not here at the end" in said and "\nFINAL RESULT 42\n" in said, said


if SANDBOX:
    @check("a sandboxed job's end is told with its exit code; what it left running still writes to the log, and ends with awl")
    def left_in_sandbox():
        r = Run(bash("(sleep 1.5; echo LATE; exec sleep 60) & echo begun; sleep 0.5; exit 3", background=True), bash("sleep 0.9; echo waited"), bash("sleep 1.5"), {"content": "x"}, env={"AWL_SANDBOX": "on"})
        said = r.results()
        log = re.search(r"output goes to (\S+\.log)\.", said[0]).group(1)
        assert "exited with code 3; output in" in said[2] and open(log).read() == "begun\nLATE\n", (said, open(log).read())
        os.unlink(log)
        end = time.time() + 2
        while copiers(r.d) and time.time() < end:
            time.sleep(0.02)
        assert not copiers(r.d), "its log's copier is still there"


@check("a job whose log was deleted goes on, and its end says so")
def deleted():
    r = Run(bash(f"{S} own & sleep 2; seq 100000", background=True), up("own"), bash("rm /tmp/awl-$PPID-job1.log; sleep 2.5"), bash("true"), FAIL)
    assert any("exited with code 0; output in /tmp/" in x and "(deleted since: that output is lost)]" in x for x in r.results()), r.results()
    stopped(r, "own")


class Page(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"the page\n")

    def log_message(self, *a):
        pass


@check("with the first names of its logs taken, as in a container restarted with its /tmp, a job starts, a command past its timeout goes on and fetch saves its page; a link there is not followed")
def taken():
    web = HTTPServer(("127.0.0.1", 0), Page)
    threading.Thread(target=web.serve_forever, daemon=True).start()
    fetch = {"tool_calls": [{"name": "fetch", "arguments": {"url": f"http://127.0.0.1:{web.server_port}/"}}]}
    names = ('for n in job1.log 1.log 1.txt; do ln -s "$PWD/bait" /tmp/awl-$$-$n; done; '
             'for i in $(seq 2 60); do for n in job$i.log $i.log; do : >/tmp/awl-$$-$n; done; [ $i -gt 20 ] || : >/tmp/awl-$$-$i.txt; done; echo $$ >pid; exec "$@"')
    r = Run(fetch, bash("echo from the job", background=True), bash("echo begun; sleep 1.5; echo went on", timeout=1), bash("sleep 1; cat /tmp/awl-$PPID-job61.log /tmp/awl-$PPID-61.log"),
            {"content": "x"}, wrap=("sh", "-c", names, "sh"), env={"AWL_MODE": "full"})
    web.shutdown()
    web.server_close()
    try:
        said = r.results()
        assert f"saved in /tmp/awl-{r.pid('pid')}-21.txt]\n1→the page" in said[0], said[0]
        assert "started background job 61 " in said[1] and "still running after 1 s: it continues as background job 62" in said[2], said[1:3]
        assert "from the job\nbegun\nwent on\n" in said[3] and not os.path.exists(f"{r.d}/bait"), said[3]
    finally:
        for n in os.listdir("/tmp"):
            if n.startswith(f"awl-{r.pid('pid')}-"):
                os.unlink(f"/tmp/{n}")


# awl with a /tmp of its own of that size (a mount of the test's own, in a user namespace)
def tmp_of(size):
    return ("unshare", "-Urm", "sh", "-c", f'mount --bind "{W}" /mnt && mount -t tmpfs -o size={size} tmpfs /tmp && mkdir -p "{W}" && mount -n --move /mnt "{W}" && cd "$PWD" && exec "$@"', "sh")


SMALL = tmp_of("1m")
if subprocess.run([*SMALL, "true"], cwd=W, stderr=subprocess.DEVNULL).returncode == 0:
    @check("a full /tmp stops no server and no job, and what is missing is said")
    def full_disk():
        seen = []

        def during(r, pid):
            talks(r, "amp", "slow", "job")
            seen.append(r)
        r = Run(bash("head -c 900000 /dev/zero >/tmp/fill; echo filled"), bash("seq 100000; echo END", background=True), bash("sleep 0.5; ls -s /tmp; tail -c 100 /tmp/awl-$PPID-job1.log"),
                bash(f"{S} amp & echo x"), bash(f"{S} slow", timeout=1), bash(f"{S} job", background=True), up("amp", "slow", "job"), bash("touch up; sleep 1.5"),
                bash("rm /tmp/fill; seq 3; sleep 0.2"), FAIL, during=during, wrap=SMALL)
        said = "\n".join(r.results())
        assert seen and "(part of it is missing: the disk was full)]" in said and "[awl: the disk was full: some output is missing here]" in said, said
        stopped(r, "amp", "slow", "job")

    for box, how in ("off", {"timeout": 1}), ("on", {"timeout": 1}), ("on", {"background": True}):
        def refilled(box=box, how=how):
            r = Run(bash("cat /dev/zero >/tmp/fill 2>/dev/null; echo filled"), bash("seq 60000; touch full; until [ -e room ]; do sleep 0.05; done; echo AFTER", **how),
                    bash("until [ -e full ]; do sleep 0.05; done; rm /tmp/fill; touch room; sleep 0.5"), bash("cat $(ls /tmp/awl-*.log | sort -V | head -n 2)"), FAIL, env={"AWL_SANDBOX": box}, wrap=SMALL)
            said = "\n".join(r.results())
            assert "exited with code 0; output in /tmp/" in said and "(part of it is missing: the disk was full)]" in said, said[-1500:]
            assert "[awl: the disk was full: some output is missing here]\nAFTER\n" in r.results()[3], r.results()[3]
        what = "a background job" if "background" in how else "a command past its timeout"
        checks.append((f"{what} whose log got nothing until /tmp had room again: the file and the notice say so (AWL_SANDBOX={box})", refilled))
    @check("the disk is full for a while: the result says which parts of the output are in the log, and they are")
    def refilled_parts():
        def lines(n):
            return f"seq 10000000 99999999 | head -c {n}000000"
        half = 32 << 20
        for fill, total, want, last in ((40, 100, r": the first and the last 32 MB of the output \(\d+ KB\) are in \S+ \(lines", half), (70, 100, r" is in \S+ up to its first (9|10) MB, and its last 32 MB\. Read", half),
                                        (40, 30, r" is in \S+ up to its first 32 MB, then part of its last 32 MB\. Read", 29000000),
                                        (70, 50, r" is in \S+ up to its first (9|10) MB, then from where the disk had room again\. Read", 49000000), (70, 0, r" is in \S+ up to its first (9|10) MB\. Read", 0)):
            r = Run(bash(f"head -c {fill}M /dev/zero >/tmp/fill; {lines(45)}; rm /tmp/fill; {lines(total)}"),
                    bash(f"log=$(ls /tmp/awl-*.log | head -n 1); cmp <(head -c 9M $log) <({lines(45)} | head -c 9M) && cmp <(tail -c {last} $log) <({lines(total)} | tail -c {last}) && echo as said"),
                    {"content": "x"}, wrap=tmp_of("80m"), env={"AWL_DEADLINE": "60"})
            said = r.results()
            assert re.search(want, said[0]) and "as said" in said[1], (fill, total, said[0][said[0].find("[…"):][:300], said[1])


else:
    print("skip a full /tmp: no mount in a user namespace here")


@check("a job that opens its output again by name keeps its log, and is stopped by a run that fails")
def reopened():
    r = Run(bash("echo a; echo b >/dev/stderr; echo c >/dev/stdout; echo d", background=True), bash("sleep 0.5; cat /tmp/awl-$PPID-job1.log"),
            bash(f"{S} name >/dev/stdout 2>&1 & true", background=True), bash(f"{S} three 3>&1 >/dev/null 2>&1 & true", background=True),
            bash(f"{S} amp >/dev/stdout 2>&1 & true"), bash(f"{S} held 3>&1 >/dev/null 2>&1 & true"), up("name", "three", "amp", "held"), FAIL)
    assert "a\nb\nc\nd\n" in r.results()[1], r.results()[1]
    stopped(r, "name", "three", "amp", "held")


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


def kept(r, text, *servers):
    """The run ended as done with this text as its answer, and left these servers."""
    try:
        j = json.loads(r.out)
        assert r.rc == 0 and j["status"] == "SUCCESS" and j["response"] == text, (r.rc, j, r.err[-500:])
        assert json.load(open(f"{r.d}/sum"))["status"] == "done", open(f"{r.d}/sum").read()
        saved = [json.loads(x) for x in open(j["conversation_id"])]
        assert [m["content"] for m in saved if m.get("role") == "assistant" and m["content"].strip()][-1] == text and saved[-1]["outcome"] == "done", saved[-3:]
        assert len(r.names()) == len(servers) and all(alive(r.pid(n)) for n in servers), r.err[-500:]
    finally:
        kill(r, *servers)


JSON = {"args": ("--output-format", "json")}
DONE = {"content": "All done."}
SUM = {"AWL_SUMMARY": "sum"}


@check("an answer, a job's end, an empty reply: the answer stands")
def stands():
    r = Run(bash("sleep 1", background=True), DONE, EMPTY, env=SUM, **JSON)
    kept(r, "All done.")
    assert len(r.asked()) == 5 and r.err.count("asking again") == 2, (len(r.asked()), r.err[-500:])


@check("an answer that waits for a job or agent, its end, an empty reply: awl asks again, and the report is the answer")
def stands_asked():
    agent = {"tool_calls": [{"name": "agent", "arguments": {"prompt": "look", "background": True}}]}, {"for": "look", "content": "Row 42.", "delay": 1}
    for work in agent, (bash("sleep 1; exit 7", background=True),):
        kept(Run(*work, {"content": "I will report when it is done."}, EMPTY, {"content": "Row 42 it is."}, env=SUM, **JSON), "Row 42 it is.")


@check("an answer, a job's end, an empty reply beside a server: the answer stands, the server goes on")
def stands_server():
    r = Run({"tool_calls": [bash(c, background=True)["tool_calls"][0] for c in (f"{S} srv", "sleep 1.5")]}, up("srv"), DONE, {"reasoning": "nothing to add", "content": ""}, env={**SUM, **BRIEF}, **JSON)
    kept(r, "All done.", "srv")
    assert len(r.asked()) == 6, len(r.asked())


@check("an answer, then empty replies while more jobs end: each end still wakes the model, and what it says last is the answer")
def stands_more():
    jobs = {"tool_calls": [bash(f"sleep {n}", background=True)["tool_calls"][0] for n in (1, 2, 3)]}
    r = Run(jobs, DONE, EMPTY, EMPTY, env=SUM, **JSON)
    kept(r, "All done.")
    assert "sleep 3) exited with code 0" in r.asked()[-1][-1]["content"], [m[-1] for m in r.asked()]
    r = Run(jobs, DONE, EMPTY, {"content": "All three ended."}, EMPTY, env=SUM, **JSON)
    kept(r, "All three ended.")


@check("a job's end, then an empty reply after a tool call, a reply cut short or none: no answer stands")
def stands_not():
    job = bash("sleep 1", background=True)
    for turns in (job, DONE, bash("true"), EMPTY), (job, EMPTY), (job, DONE, {"content": "half", "finish": "length"}, EMPTY), (job, DONE, {"content": "partial words", "cut": 3}, EMPTY):
        r = Run(*turns, env=LONG, **JSON)
        j = json.loads(r.out)
        assert r.rc == 1 and j["status"] == "ERROR" and not j["response"] and "in 3 replies in a row" in r.err, (turns, r.rc, j, r.err[-300:])


@check("an answer, a job's end, empty replies, then the stop point, the budget or an error before awl has asked twice more: the answer stands, the server goes on")
def stands_cut():
    work = {"tool_calls": [bash(c, background=True)["tool_calls"][0] for c in ("sleep 1", f"{S} srv")]}
    slow, status, big = {"content": "", "delay": 1.6}, {"content": "status."}, {"prompt_tokens": 60000, "completion_tokens": 10}
    for after, env, why in (((slow,), {"AWL_DEADLINE": "4"}, "AWL_DEADLINE"), ((EMPTY, FAIL), LONG, "HTTP 400: no"), ((EMPTY, {"drop": True}), LONG, "Closed"),
                            (({**EMPTY, "usage": big},), {**LONG, "AWL_BUDGET_TOKENS": "61000"}, "AWL_BUDGET_TOKENS")):
        r = Run(work, up("srv"), status, *after, env={**SUM, **env}, **JSON)
        kept(r, "status.", "srv")
        assert f"no other reply came ({why}" in r.err and r.err.count("asking again") in (1, 2), (why, r.err[-500:])
    for after, env, status in ((slow, {"AWL_DEADLINE": "4"}, "ERROR"), (FAIL, LONG, "ERROR")):
        r = Run(work, up("srv"), after, env=env, **JSON)
        stopped(r, "srv")
        assert r.rc == 1 and json.loads(r.out)["status"] == status, (r.rc, r.out)


@check("an answer, a job's end, an empty reply, then a reply that brought text or a call and was cut: the answer does not stand, however the run goes on")
def stands_brought():
    job, status, said = bash("sleep 1", background=True), {"content": "The tests are running."}, "The tests are running.\n"
    text, call = {"content": "Three tests failed, so I will", "cut": 8}, {**bash("echo rm -rf build"), "cut": 3}
    thought, last = {"reasoning": "nothing more to say here", "content": "", "cut": 4}, {"content": "Three failed."}
    long = {"status": 400, "content": "This model's maximum context length is 9 tokens. Your request has 10 tokens."}
    near = {"AWL_DEADLINE": "4"}
    cases = [((EMPTY, text), LONG, "error", said + "Three tests failed, so I wil\n"), ((EMPTY, call, FAIL), LONG, "error", said), ((EMPTY, call, last), LONG, "done", said + "Three failed.\n")]
    for cut in text, call:
        cases += [((EMPTY, cut, last), LONG, "done", None), ((EMPTY, cut), {**LONG, "AWL_BUDGET_TOKENS": "18000"}, "budget", None), ((EMPTY, cut, EMPTY, {**EMPTY, "delay": 9}), near, "deadline", None)]
        cases += [((EMPTY, cut, *x), LONG, "error", None) for x in ((FAIL,), (thought, FAIL), (EMPTY, FAIL), (EMPTY,), (long,))] + [((EMPTY, *[cut] * 9), near, "deadline", None)]

    def go(case):
        after, env, end, text = case
        r = Run(job, status, *after, env={**SUM, **env}, **({} if text else JSON))
        what = (after, r.rc, r.out, r.err[-500:])
        assert "the answer before it stands" not in r.err and r.rc == (end != "done") and json.load(open(f"{r.d}/sum"))["status"] == end, what
        if text:
            assert r.out == text, what
        else:
            j = json.loads(r.out)
            assert j["status"] == ("SUCCESS" if end == "done" else "ERROR") and (end != "done" or j["response"] == last["content"]), what
    with ThreadPoolExecutor(8) as ex:
        list(ex.map(go, cases))
    r = Run(job, status, EMPTY, thought, FAIL, env={**SUM, **LONG}, **JSON)
    kept(r, "The tests are running.")


@check("an answer stands when only a background agent's end came after it, or a reply of thinking alone cut off by a lost connection too")
def stands_agent():
    r = Run({"tool_calls": [{"name": "agent", "arguments": {"prompt": "look", "background": True}}]}, {"for": "look", "content": "Row 42.", "delay": 1}, DONE, EMPTY, env=SUM, **JSON)
    kept(r, "All done.")
    assert "Row 42." in r.asked()[-1][-1]["content"], r.asked()[-1][-1]
    r = Run(bash("sleep 1", background=True), DONE, {"reasoning": "partial thought", "content": "", "cut": 3}, EMPTY, env=SUM, **JSON)
    kept(r, "All done.")


@check("an answer stands when the context is reset between the job's end and the empty reply")
def stands_reset():
    def used(turn, n):
        return {**turn, "usage": {"prompt_tokens": n, "completion_tokens": 500}}
    r = Run(used(bash("sleep 1.5", background=True), 3000), used(bash("seq 9000"), 3200), used(bash("seq 9000 18000"), 9000), used(DONE, 16900), EMPTY, env={**SUM, "AWL_CTX": "20000"}, **JSON)
    kept(r, "All done.")
    a = r.asked()
    assert len(a) == 7 and "exited with code 0" in a[4][-1]["content"] and "\n\n[Context reset" in a[4][1]["content"], [(m["role"], m["content"][:300]) for m in a[-1][1:]]


@check("an answer, a job's end, then the stop point, the budget or an error at once: the answer stands")
def stands_at_once():
    job = bash("sleep 0.5", background=True)
    for turns, env, why in (((DONE, FAIL), LONG, "HTTP 400: no"), (({**DONE, "usage": {"prompt_tokens": 60000, "completion_tokens": 10}},), {**LONG, "AWL_BUDGET_TOKENS": "61000"}, "AWL_BUDGET_TOKENS"),
                            (({**DONE, "delay": 3.8},), {"AWL_DEADLINE": "4"}, "AWL_DEADLINE")):
        r = Run(job, *turns, env={**SUM, **env}, **JSON)
        kept(r, "All done.")
        assert f"no other reply came ({why}); the answer before it stands" in r.err and "asking again" not in r.err, (why, r.err[-500:])


@check("an answer, a job's end, a reply of thinking alone cut at a limit, for a loop or with a call that is not sent back, then empty replies: the answer stands")
def stands_thought():
    job, call = bash("sleep 0.5", background=True), '<tool_call>{"name": "bash", "arguments": {"command": "ls"}}</tool_call>'
    loop = "The same passage of thought again, word for word, about parsers and the way they read their input text. " * 3 + "\n"
    for thought, env, said in (({"reasoning": "hm", "finish": "length"}, {}, "cut off at the token limit while thinking"), ({"reasoning": "hm hm " * 3000}, {"AWL_THINK_MAX": "1024"}, "(AWL_THINK_MAX)"),
                               ({"reasoning": loop * 60}, {}, "reasoning kept repeating"), ({"reasoning": call}, {"AWL_KEEP_REASONING": "0"}, "sent an empty reply")):
        r = Run(job, DONE, {"content": "", **thought}, EMPTY, env={**SUM, **LONG, **env}, **JSON)
        kept(r, "All done.")
        assert said in r.err and r.err.count("asking again") == 2, (said, r.err[-500:])
    r = Run(job, DONE, {"content": "", "reasoning": loop * 60}, env={**SUM, **LONG}, **JSON)
    kept(r, "All done.")
    r = Run(job, DONE, {"content": "", "reasoning": call}, EMPTY, env=LONG, **JSON)
    assert r.rc == 1 and "wrote a bash call as text" in r.err and "written as text" in r.asked()[4][-1]["content"], (r.rc, r.err[-500:])


@check("an answer that stands is what awl --sub prints")
def stands_sub():
    job, env = bash("sleep 0.5", background=True), {**LONG, "AWL_SANDBOX": "on"}  # without a sandbox a subagent runs no command
    for after in (EMPTY,), (EMPTY, FAIL), (FAIL,):
        r = Run(job, DONE, *after, env=env, args=("--sub",))
        if re.match(r"not run: .*(the sandbox did not start|bwrap is missing)", r.results()[0]):  # no job, so nothing comes after the answer
            assert (r.rc, r.out.strip(), len(r.asked())) == (0, "All done.", 2), (r.rc, r.out, r.err[-500:])
            continue
        assert "exited with code 0" in r.asked()[2][-1]["content"], r.asked()[-1][-1]
        assert r.rc == 0 and r.out.strip() == "All done.", (after, r.rc, r.out, r.err[-500:])


@check("a session that is not saved: Ctrl-C in the summary ends the run with no other request, and the summary is not the response")
def summary_stop():
    def used(turn, n):
        return {**turn, "usage": {"prompt_tokens": n, "completion_tokens": 500}}

    def stop(r, pid):
        end = time.time() + 20
        while '"tool_choice": "none"' not in open(f"{r.d}/log").read() and time.time() < end:
            time.sleep(0.02)
        os.kill(pid, signal.SIGINT)
    env = {**LONG, "XDG_STATE_HOME": "/dev/null", "AWL_CTX": "20000"}
    first, fill = used(bash("touch up; sleep 2", background=True), 2000), [used(bash("seq 2000"), 2500), used(bash("seq 2000 4000"), 5000)]
    summary = {"content": "SUMMARY: the goal is X, the parser is half ported."}
    long = {"status": 400, "content": "This model's maximum context length is 20000 tokens. Your request has 21000 tokens."}
    for turns in (used(bash("true"), 16900),), (used(DONE, 16900),), (used(DONE, 12000), long):
        r = Run(first, *fill, *turns, {**summary, "delay": 5}, FAIL, during=stop, env=env, **JSON)
        j, asks = json.loads(r.out), [json.loads(x) for x in open(f"{r.d}/log")]
        assert r.rc == 130 and j["status"] == "CANCELLED" and "SUMMARY" not in j["response"], (turns, r.rc, j, r.err[-500:])
        assert len(asks) == 4 + len(turns) and asks[-1].get("tool_choice") == "none", (turns, len(asks))
    r = Run(first, *fill, used(bash("true"), 16900), summary, FAIL, env=env, **JSON)
    j = json.loads(r.out)
    assert r.rc == 1 and j["status"] == "ERROR" and "SUMMARY" not in j["response"] and "SUMMARY" in r.asked()[-1][1]["content"], (r.rc, j, r.err[-500:])


def one(c):
    try:
        t0 = time.time()
        c[1]()
        return f"ok   {c[0]} ({time.time() - t0:.1f} s)"
    except Exception as e:
        return f"FAIL {c[0]}: {type(e).__name__}: {str(e)[:700]}"


with ThreadPoolExecutor(6) as ex:
    said = list(ex.map(one, [c for c in checks if ONLY in c[0]]))
print("\n".join(said))
sys.exit(any(x.startswith("FAIL") for x in said))
