#!/usr/bin/env python3
"""What do the snapshots for /undo cost, before and after a command, as the project grows? (#421)

  arena/measure_undo.py [zig-out/bin/awl] [--files 100,10000,100000] [--repeats 20] [--sessions 2]
                        [--dirty 5] [--seconds 18] [--total 155] [--dir /var/tmp]

No model, no root, no network but localhost. Needs git; without bubblewrap the sandboxed rows are "unknown".
awl takes snapshots for /undo only in its terminal interface (under -p there is no /undo, and a snapshot only for a
setting such as AWL_CHANGES), so the script drives that through a pseudo-terminal, against a model server of its own
whose replies say "run the command `:`".
A time is from that reply, sent in one piece, to awl's next request: the command, all awl does around it, and nothing
of a model. The bare command and bubblewrap are timed from their start to their exit.

Each tree is a git project with one packed commit, 100 files of 2 KB to a folder, all of them older than any snapshot
(see settle()). "dirty": --dirty percent of the files changed and as many new ones added. Four commands are told
apart, as awl does different work for each:
  new folder    a session's first command where awl has no snapshot yet: every file is read and stored
  known folder  a session's first command where an earlier session left one
  turn's first  the first command after a prompt: awl also lists what the snapshot leaves out, and permissions
  later         any other: one snapshot before it, one after
In the sandbox, a session's first snapshot also starts a second sandbox, in which awl runs git: with "undo on" the two
first commands hold that start, whatever the size of the tree.
"undo off" is the same awl and tree with the mark awl itself leaves on a folder whose first snapshot took too
long: awl then takes none there for a day. It has one kind of first command, which stands beside both.

What has to hold, or the script stops with an error: with undo on, awl's record of each command names the tree
before and after it, awl's snapshot repository holds a file that a command wrote, and /undo removes that file;
with undo off no record names a tree and /undo leaves the file; every command ran, in the sandbox where the
row says so. When awl gives up (after 5 s for a session's first snapshot, and up to 2 s before them on a copy
of the project's packs; after 2 s for a later one), that is said, and what cannot be measured then is "unknown".

--repeats: commands timed per row (half of them a turn's first), over --sessions sessions. --seconds: an awl
setting starts no new turn after this long; --total: nor the script a new setting. n says how many there were.
Everything is in one folder under --dir, removed at the end, also after Ctrl-C; only awl's own log of a command that
runs is in /tmp (awl-PID-N.log), and goes too.
"""
import argparse
import ctypes
import fcntl
import glob
import http.server
import json
import math
import os
import pty
import random
import re
import shutil
import signal
import statistics
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

PROOF = "awl-undo-proof.txt"
NOTHING = ":"
CASES = ("new folder", "known folder", "turn's first", "later")
GIT_ENV = {"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "LC_ALL": "C", "PATH": os.environ.get("PATH", "/usr/bin:/bin")}


class Broken(Exception):
    """A precondition does not hold: the numbers would not be what the table says."""


def need(ok, what):
    if not ok:
        raise Broken(what)


def ms_since(t):
    return (time.perf_counter() - t) * 1000


# ---- the model server ----

class Model(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Reply)
        self.lock = threading.Lock()
        self.plan, self.took, self.sent, self.n = [], {}, {}, 0
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def handle_error(self, *_):  # awl was stopped with a connection open
        pass


class Reply(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self):
        super().setup()
        self.connection.setsockopt(6, 1, 1)  # TCP_NODELAY

    def log_message(self, *_):
        pass

    def send(self, body, kind):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()

    def do_GET(self):
        self.send(json.dumps({"object": "list", "data": [{"id": "none", "object": "model"}]}).encode(), "application/json")

    def do_POST(self):
        came = time.perf_counter()
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
        srv, last = self.server, (body.get("messages") or [{}])[-1]
        delta, end, call = {"role": "assistant", "content": "done"}, "stop", None
        with srv.lock:
            if last.get("role") == "tool" and last.get("tool_call_id") in srv.sent:
                srv.took[last["tool_call_id"]] = (came - srv.sent.pop(last["tool_call_id"])) * 1000
            if body.get("tools") and srv.plan:
                srv.n += 1
                call, end = f"call_{srv.n}", "tool_calls"
                delta = {"role": "assistant", "tool_calls": [{"index": 0, "id": call, "type": "function", "function": {
                    "name": "bash", "arguments": json.dumps({"command": srv.plan.pop(0)})}}]}
        out = b""
        for d, f, use in ((delta, None, None), ({}, end, {"prompt_tokens": 9, "completion_tokens": 9, "total_tokens": 18})):
            ev = {"id": "x", "object": "chat.completion.chunk", "model": "none", "choices": [{"index": 0, "delta": d, "finish_reason": f}]}
            out += b"data: " + json.dumps(dict(ev, usage=use) if use else ev).encode() + b"\n\n"
        if call:
            srv.sent[call] = time.perf_counter()
        self.send(out + b"data: [DONE]\n\n", "text/event-stream")


# ---- awl in a pseudo-terminal ----

class Awl:
    pids = []  # of every awl started

    def __init__(self, awl, model, tree, home, state, sandbox):
        self.model, self.state, self.out, self.turns = model, state, b"", 0
        self.old = set(self.files())
        run = os.path.join(home, "run")
        env = dict(PATH=GIT_ENV["PATH"], LANG="C.UTF-8", TERM="xterm-256color", HOME=home, XDG_CONFIG_HOME=os.path.join(home, ".config"),
                   XDG_STATE_HOME=state, XDG_RUNTIME_DIR=run, AWL_URL=f"http://127.0.0.1:{model.server_port}", AWL_MODEL="none",
                   AWL_ACCOUNTS="off", AWL_AGY="off", AWL_NOTIFY="off", AWL_MODE="auto" if sandbox else "full")
        if not sandbox:
            env["AWL_SANDBOX"] = "off"
        self.fd, tty = pty.openpty()
        fcntl.ioctl(tty, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
        self.p = subprocess.Popen([awl], cwd=tree, env=env, stdin=tty, stdout=tty, stderr=tty, start_new_session=True,
                                  preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
        Awl.pids.append(self.p.pid)
        os.close(tty)
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()
        self.wait(lambda: "› ".encode() in self.out, "show its prompt")

    def read(self):
        while True:
            try:
                b = os.read(self.fd, 65536)
            except OSError:
                return
            if not b:
                return
            self.out += b

    def screen(self):
        return re.sub(r"\x1b(\[[?>0-9;]*[A-Za-z]|[\]_][^\x07\x1b]*(\x07|\x1b\\)?|.)", "", self.out.decode("utf-8", "replace"))

    def wait(self, ready, what, limit=60):
        end = time.monotonic() + limit
        while not ready():
            need(self.p.poll() is None and time.monotonic() < end, f"awl did not {what}; the end of its screen: {self.screen()[-600:]!r}")
            time.sleep(0.005)

    def files(self):
        return glob.glob(os.path.join(self.state, "awl", "sessions", "*.jsonl"))

    def records(self):
        """What awl recorded about this session: its own `awl` records, whole lines only."""
        out = []
        for f in set(self.files()) - self.old:
            for line in open(f, encoding="utf-8", errors="replace"):
                if '"awl":' in line and line.endswith("\n"):
                    r = json.loads(line)
                    if "awl" in r:
                        out.append(r)
        return out

    def turn(self, commands):
        """One prompt, whose reply runs `commands` one by one. [(ms, awl's record of it)]"""
        self.turns += 1
        with self.model.lock:
            first, self.model.plan = self.model.n + 1, list(commands)
        os.write(self.fd, b"go\r")
        self.wait(lambda: sum(r["awl"] == "end" for r in self.records()) >= self.turns, "end its turn")
        told = {r.get("id"): r for r in self.records() if r["awl"] == "tool"}
        out = []
        for i in range(first, first + len(commands)):
            r, ms = told.get(f"call_{i}"), self.model.took.get(f"call_{i}")
            need(r and ms is not None, f"awl did not run command {i - first + 1} of a turn")
            need(r.get("status") == "ok" and r.get("exit") == 0, f"a command did not end well: {r}")
            need(ms >= r["ms"] - 1, f"awl recorded {r['ms']} ms for a command that took {ms:.1f} ms from outside")
            out.append((ms, r))
        return out

    def say(self, text, pattern):
        """Type a /command; what the screen then shows that matches `pattern`."""
        at = len(self.out)
        os.write(self.fd, text.encode() + b"\r")
        found = []

        def seen():
            plain = " ".join(re.sub(r"\x1b(\[[?>0-9;]*[A-Za-z]|[\]_][^\x07\x1b]*(\x07|\x1b\\)?|.)", " ", self.out[at:].decode("utf-8", "replace")).split())
            found[:] = re.findall(pattern, plain)
            return bool(found)
        self.wait(seen, f"answer {text}")
        return found[0]

    def stop(self):
        if self.p.poll() is None:
            self.p.terminate()
            try:
                self.p.wait(3)
            except subprocess.TimeoutExpired:
                self.p.kill()
                self.p.wait()
        self.reader.join(3)
        os.close(self.fd)


# ---- trees ----

def git(tree, *a, stdin=None):
    r = subprocess.run(["git", "-C", tree, *a], input=stdin, capture_output=True, env=GIT_ENV)
    need(r.returncode == 0, f"git {a[0]} failed: {r.stderr.decode(errors='replace')[-300:]}")
    return r.stdout


def make_tree(tree, n):
    """`n` files in one commit, which git holds in a pack, as a clone does."""
    rnd = random.Random(421)
    words = ["".join(rnd.choices("abcdefghijklmnopqrstuvwxyz_", k=rnd.randint(2, 9))) for _ in range(3000)]
    text = " ".join(rnd.choices(words, k=60000)).encode()
    os.mkdir(tree)
    git(tree, "init", "-q", "-b", "main")
    p = subprocess.Popen(["git", "-C", tree, "-c", "fastimport.unpackLimit=0", "fast-import", "--quiet"], stdin=subprocess.PIPE, env=GIT_ENV)
    try:
        p.stdin.write(b"commit refs/heads/main\ncommitter t <t@localhost> 1700000000 +0000\ndata 1\nx\n")
        for i in range(n):
            at = rnd.randrange(len(text) - 2000)
            body = b"file %d\n" % i + text[at:at + 1990] + b"\n"
            p.stdin.write(b"M 644 inline d%d/e%d/f%d.txt\ndata %d\n%s\n" % (i // 10000, i // 100 % 100, i, len(body), body))
        p.stdin.close()
    except BrokenPipeError:  # git ended: its exit code says so below
        pass
    finally:
        try:
            p.stdin.close()
        except BrokenPipeError:
            pass
    need(p.wait() == 0, "git fast-import failed")
    git(tree, "-c", f"checkout.workers={os.cpu_count()}", "reset", "-q", "--hard")
    settle(tree)
    git(tree, "update-index", "-q", "--refresh")
    need(len(git(tree, "ls-files").split()) == n and status(tree) == (0, 0), "the tree made is not the one asked for")


def make_dirty(tree, n, percent):
    k = max(1, n * percent // 100)
    for i in range(k):
        f = i * (n // k)
        with open(f"{tree}/d{f // 10000}/e{f // 100 % 100}/f{f}.txt", "ab") as o:
            o.write(b"changed\n")
        with open(f"{tree}/d{f // 10000}/e{f // 100 % 100}/new{f}.txt", "wb") as o:
            o.write(b"new %d\n" % f * 200)
    settle(tree)
    need(status(tree) == (k, k), f"the dirty tree has not {k} changed and {k} new files")
    return k


def settle(tree):
    """Wait until the disk's clock is in a later second than the files just written. git cannot trust the time of a file
    as old, to the second, as its index, and would read it again in every snapshot: a project's files are older."""
    probe = tree + ".clock"

    def now():
        with open(probe, "w") as f:
            f.write("x")
        return int(os.stat(probe).st_mtime)
    written, end = now(), time.monotonic() + 10
    while now() <= written:
        need(time.monotonic() < end, "the time of new files does not advance")
        time.sleep(0.02)
    os.unlink(probe)


def status(tree):
    """(changed, new) files, as git sees them."""
    lines = git(tree, "status", "--porcelain", "-uall").decode().splitlines()
    new = sum(x.startswith("??") for x in lines)
    return len(lines) - new, new


# ---- what is measured ----

def timed(argv, cwd, env, n, seconds):
    out, end = [], time.monotonic() + seconds
    while len(out) < n and (not out or time.monotonic() < end):
        t = time.perf_counter()
        r = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        out.append(ms_since(t))
        need(r.returncode == 0, f"{argv[0]} failed: {r.stderr.decode(errors='replace')[-300:]}")
    return out


def bwrap_args(tree, home, state):
    """bubblewrap with the main options and mounts that awl gives it (options() in src/sandbox.zig), without its
    seccomp filter and the masks that depend on what is installed. awl starts its own once and joins it for each command."""
    return ["bwrap", "--unshare-user", "--unshare-pid", "--unshare-ipc", "--unshare-net", "--new-session", "--die-with-parent",
            "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--bind", "/tmp", "/tmp", "--tmpfs", home,
            "--bind", tree, tree, "--tmpfs", state, "--bind", f"{tree}/.git", f"{tree}/.git",
            "--ro-bind", f"{tree}/.git/config", f"{tree}/.git/config", "--ro-bind", f"{tree}/.git/hooks", f"{tree}/.git/hooks",
            "--remount-ro", home, "--", "/bin/bash", "-c", NOTHING]


def by_hand(tree, shadow, repeats, seconds):
    """awl's git calls for a snapshot (setup(), copyPacked() and tree() in src/undo.zig), from here, with no time limit
    and no sandbox: what a new folder's first snapshot takes, and then a command's two. A session's first command is more
    than the first of these: a second snapshot, and the list of what the snapshot leaves out."""
    env = dict(GIT_ENV, GIT_DIR=shadow, GIT_WORK_TREE=tree, GIT_INDEX_FILE=f"{shadow}/s-index")

    def call(*a, stdin=None, extra=None):
        r = subprocess.run(["git", *a], cwd=tree, env=dict(env, **(extra or {})), input=stdin, capture_output=True)
        need(r.returncode == 0, f"git {a[0]} by hand failed: {r.stderr.decode(errors='replace')[-300:]}")
        return r.stdout

    def snapshot():
        call("ls-files", "-z", "-o", "-m", "--exclude-standard")
        call("add", "-A", "--ignore-errors")
        return call("write-tree").strip()
    os.makedirs(shadow)
    t = time.perf_counter()
    call("init", "-q", "--template=")
    os.makedirs(f"{shadow}/info", exist_ok=True)
    with open(f"{shadow}/info/attributes", "w") as f:
        f.write("* -text -eol -ident -filter -working-tree-encoding -diff -merge\n")
    held = call("ls-files", "-s", "-z", extra={"GIT_INDEX_FILE": f"{tree}/.git/index"})
    packed = {"GIT_ALTERNATE_OBJECT_DIRECTORIES": f"{tree}/.git/objects"}
    ask = list(dict.fromkeys(x.split()[1] for x in held.split(b"\0") if x))
    asked, want = set(ask), []
    for _ in range(10):  # the files' objects, then what those are deltas of, and so on
        if not ask or len(ask) < 100 and want:
            break
        told = call("cat-file", "--batch-check=%(objectname) %(deltabase) %(objectsize)", stdin=b"\n".join(ask) + b"\n", extra=packed)
        rows = [x.split() for x in told.splitlines()]
        want += [x[0] for x in rows]
        ask = [b for b in dict.fromkeys(x[1] for x in rows) if b.strip(b"0") and b not in asked]
        asked.update(ask)
    call("-c", "pack.compression=1", "pack-objects", "-q", "--window=0", "--delta-base-offset", f"{shadow}/objects/pack/pack",
         stdin=b"\n".join(want) + b"\n", extra=packed)
    first = snapshot()
    new = [ms_since(t)]
    pairs, end = [], time.monotonic() + seconds
    while len(pairs) < repeats and (not pairs or time.monotonic() < end):
        t = time.perf_counter()
        same = snapshot() == first == snapshot()
        pairs.append(ms_since(t))
        need(same, "two snapshots of an unchanged tree differ")
    return new, pairs


def shadow_of(state):
    found = [d for d in glob.glob(os.path.join(state, "awl", "sessions", "undo", "*")) if re.fullmatch("[0-9a-f]{16}", os.path.basename(d))]
    need(len(found) == 1, f"expected one snapshot repository of awl's, found {len(found)}")
    return found[0]


def prove(a, tree, state, on):
    """A command writes a file; then undo has it, and takes it away again (or, with undo off, neither)."""
    path = os.path.join(tree, PROOF)
    _, r = a.turn([f"echo measured >{PROOF}"])[0]
    need(os.path.exists(path), "the command that writes a file wrote none")
    trees = r.get("tree_before"), r.get("tree_after")
    if on and all(trees):
        def holds(t):
            g = subprocess.run(["git", "--git-dir", shadow_of(state), "cat-file", "-p", f"{t}:{PROOF}"], capture_output=True, env=GIT_ENV)
            return g.stdout if g.returncode == 0 else None
        need((holds(trees[0]), holds(trees[1])) == (None, b"measured\n"), "awl's snapshot repository does not hold what the command wrote")
        a.say("/undo", re.escape(f"removed {PROOF}"))
        need(not os.path.exists(path), "/undo left the file that a command wrote")
        return None
    why = a.say("/undo", r"nothing to undo.{0,400}")
    need(os.path.exists(path), "undo was off, and yet /undo removed a file")
    os.unlink(path)
    return why


class Setting:
    """awl on one tree, with or without the sandbox, with undo on or off: its times by case, and why undo stopped."""
    def __init__(self):
        self.ms, self.gave_up, self.past = {c: [] for c in CASES}, None, []


def measure(ctx, tree, sandbox, folder=None):
    """`folder`: the name of awl's snapshot repository for this tree, to mark as too big: undo is then off."""
    on, s = folder is None, Setting()
    end, turns = time.monotonic() + ctx.seconds, max(1, math.ceil(ctx.repeats / 2 / ctx.sessions))

    def one(a, commands, cases):
        for (ms, r), case in zip(a.turn(commands), cases):
            s.past.append(ms - r["ms"])
            trees = [k for k in ("tree_before", "tree_after") if r.get(k)]
            if on and len(trees) < 2:
                s.gave_up = s.gave_up or (case, ms)
            elif on:
                need(r["tree_before"] == r["tree_after"], "a command that does nothing changed the tree")
                s.ms[case].append(ms)
            else:
                need(not trees, "undo was to be off, and awl took a snapshot")
                s.ms[case].append(ms)
        return s.gave_up is None

    def session(state, first, more):
        a = Awl(ctx.awl, ctx.model, tree, ctx.home, state, sandbox)
        try:
            going = one(a, [NOTHING], [first])
            started = [r for r in a.records() if r["awl"] == "start"][0]
            need((started.get("ui"), started.get("sandbox")) == ("tui", "on" if sandbox else "off"), f"awl did not start as asked: {started}")
            for _ in range(turns if more else 0):
                if not going or time.monotonic() > end and s.ms["later"]:
                    break
                going = one(a, [NOTHING, NOTHING], CASES[2:])
            if more or not going:
                why = prove(a, tree, state, on and going)
                if on and not going:
                    need("too long" in why or "too big" in why, f"awl took no snapshots, and not for their time: {why!r}")
        finally:
            a.stop()

    for i in range(ctx.sessions):
        if i and time.monotonic() > end:
            break
        state = tempfile.mkdtemp(prefix="state-", dir=ctx.work)
        if on:
            session(state, "new folder", False)
            s.folder = os.path.basename(shadow_of(state))
            if s.gave_up:
                break
            session(state, "known folder", True)
            if s.gave_up:
                break
        else:
            mark = os.path.join(state, "awl", "sessions", "undo", folder)
            os.makedirs(mark, mode=0o700)
            open(os.path.join(mark, "too-big"), "w").close()
            session(state, "new folder", True)
        shutil.rmtree(state)
    if not on:
        s.ms["known folder"] = s.ms["new folder"]
    return s


# ---- the report ----

def num(x):
    return f"{x:.1f}" if x < 100 else f"{x:.0f}"


def stats(ms):
    """n, p50, p90 (nearest rank, from 10 samples on), the largest: a cell of four columns."""
    if not ms:
        return f"{0:>4}{'unknown':>9}{'unknown':>9}{'unknown':>9}"
    ms = sorted(ms)
    p90 = num(ms[math.ceil(0.9 * len(ms)) - 1]) if len(ms) >= 10 else "unknown"
    return f"{len(ms):>4}{num(statistics.median(ms)):>9}{p90:>9}{num(ms[-1]):>9}"


def adds(on, off):
    return "unknown" if not on or not off else f"{statistics.median(on) - statistics.median(off):+.1f}"


def load():
    return os.getloadavg()[0]


def first_match(path, pattern):
    try:
        m = re.search(pattern, open(path).read(), re.M)
        return m.group(1).strip() if m else "unknown"
    except OSError:
        return "unknown"


def filesystem(path):
    best = ("", "unknown")
    for line in open("/proc/self/mounts"):
        _, at, kind = line.split()[:3]
        if (path + "/").startswith(at.rstrip("/") + "/") and len(at) >= len(best[0]):
            best = (at, kind)
    return best[1]


def one_tree(ctx, tree, name):
    print(f"\n{name}", flush=True)
    print(f"  {'':<34}{'n':>4}{'p50':>9}{'p90':>9}{'max':>9}")
    empty = tempfile.mkdtemp(prefix="state-", dir=ctx.work)
    print(f"  {'bash -c : alone':<34}{stats(timed(['/bin/bash', '-c', NOTHING], tree, GIT_ENV, ctx.repeats, 2))}")
    boxed = timed(bwrap_args(tree, ctx.home, empty), tree, GIT_ENV, ctx.repeats, 2) if ctx.bwrap else []
    print(f"  {'bash -c : in a bubblewrap':<34}{stats(boxed)}")
    new, pair = ([], []) if ctx.late() else by_hand(tree, os.path.join(ctx.work, "by-hand"), ctx.repeats // 2, ctx.seconds / 2)
    shutil.rmtree(os.path.join(ctx.work, "by-hand"), ignore_errors=True)
    print(f"  {'the git calls by hand: new folder':<34}{stats(new)}")
    print(f"  {'the git calls by hand: later':<34}{stats(pair)}", flush=True)
    row = {}
    for sandbox in (True, False):
        what = "in the sandbox" if sandbox else "AWL_SANDBOX=off"
        if sandbox and not ctx.bwrap or ctx.late():
            print(f"  awl, {what}: unknown ({'no time left: --total' if ctx.late() else 'bubblewrap is missing or cannot start'})")
            continue
        on = measure(ctx, tree, sandbox)
        off = measure(ctx, tree, sandbox, on.folder)
        print(f"  {'awl, ' + what:<21}{'undo on:':>13}{'n':>4}{'p50':>9}{'p90':>9}{'max':>9}{'undo off:':>12}{'n':>4}{'p50':>9}{'p90':>9}{'max':>9}{'undo adds':>12}")
        for c in CASES:
            row[sandbox, c] = adds(on.ms[c], off.ms[c]), len(on.ms[c]), len(off.ms[c])
            beside = f"{'the same samples as above':>31}" if c == "known folder" and off.ms[c] else stats(off.ms[c])
            print(f"    {c:<30}{stats(on.ms[c])}{'':>12}{beside}{row[sandbox, c][0]:>12}")
        if on.gave_up:
            c, ms = on.gave_up
            print(f"    awl gave up its snapshots at a command of the kind \"{c}\", which took {num(ms)} ms; the session goes on without /undo for commands")
        past = on.past + off.past
        print(f"    (awl's own records give the same times less {num(statistics.median(past))} ms at the median, {num(max(past))} ms at most)", flush=True)
    return row


class Ctx:
    pass


def main(ctx, sizes, dirty):
    summary = []
    for n in sizes:
        disk = os.statvfs(ctx.work)
        need(disk.f_bavail * disk.f_frsize > n * 40000 + (1 << 28), f"not enough free space in {ctx.work} for {n} files: name another folder with --dir")
        need(disk.f_files == 0 or disk.f_favail > n * 5 + 10000, f"not enough free inodes in {ctx.work} for {n} files: name another folder with --dir")
        if ctx.late():
            print(f"\n{n} files: unknown (no time left: --total)")
            summary += [(f"{n} {k}", {}) for k in ("clean", "dirty")]
            continue
        tree, t = os.path.join(ctx.work, f"tree-{n}"), time.perf_counter()
        make_tree(tree, n)
        summary.append((f"{n} clean", one_tree(ctx, tree, f"{n} files, clean (made in {ms_since(t) / 1000:.1f} s)")))
        need(status(tree) == (0, 0), "the clean tree was changed while it was measured")
        k = make_dirty(tree, n, dirty)
        summary.append((f"{n} dirty", one_tree(ctx, tree, f"{n} files, dirty: {k} changed, {k} new")))
        need(status(tree) == (k, k), "the dirty tree was changed while it was measured")
        shutil.rmtree(tree)
    print("\nWhat undo adds to one command, in ms: p50 with undo on less p50 with it off (samples on/off)")
    print(f"  {'files':<14}" + "".join(f"{c:>20}" for c in CASES))
    for sandbox in (True, False):
        print(f"  {'in the sandbox' if sandbox else 'AWL_SANDBOX=off'}")
        for name, row in summary:
            print(f"  {name:<14}" + "".join(f"{'%s (%d/%d)' % row.get((sandbox, c), ('unknown', 0, 0)):>20}" for c in CASES))


def descendants():
    kids = {}
    for p in glob.glob("/proc/[0-9]*/stat"):
        try:
            pid, rest = open(p).read().split(" ", 1)
            kids.setdefault(int(rest.rsplit(")", 1)[1].split()[1]), []).append(int(pid))
        except (OSError, ValueError, IndexError):
            pass
    out, look = [], [os.getpid()]
    while look:
        found = kids.get(look.pop(), [])
        out += found
        look += found
    return out


def clean(work, began):
    """Every process this script started, its folder, and the file in /tmp where a killed awl kept its command's output."""
    for _ in range(100):
        left = descendants()
        if not left:
            break
        for pid in left:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        try:
            while os.waitpid(-1, os.WNOHANG)[0]:
                pass
        except ChildProcessError:
            pass
        time.sleep(0.02)
    for f in [f for pid in Awl.pids for f in glob.glob(f"/tmp/awl-{pid}-*.log")]:
        if os.lstat(f).st_uid == os.getuid() and os.lstat(f).st_mtime >= began - 1:  # not an older awl's of that number
            os.unlink(f)
    for _ in range(3):
        shutil.rmtree(work, ignore_errors=True)
    left = descendants()
    if left or os.path.exists(work):
        print(f"left behind: processes {left}, folder {work if os.path.exists(work) else 'none'}", file=sys.stderr)


def stop(*_):
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, signal.SIG_IGN)  # once is enough: the folder has to go
    raise KeyboardInterrupt


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("awl", nargs="?", default="zig-out/bin/awl")
    ap.add_argument("--files", default="100,10000,100000")
    ap.add_argument("--repeats", type=int, default=20)
    ap.add_argument("--sessions", type=int, default=2)
    ap.add_argument("--dirty", type=int, default=5, metavar="PERCENT")
    ap.add_argument("--seconds", type=float, default=18)
    ap.add_argument("--total", type=float, default=155)
    ap.add_argument("--dir", default="/var/tmp" if os.access("/var/tmp", os.W_OK) else tempfile.gettempdir())
    o = ap.parse_args()
    sizes = [int(x) for x in o.files.split(",")]
    if min(sizes) < 1 or o.repeats < 2 or o.sessions < 1 or not 1 <= o.dirty <= 100:
        ap.error("--files and --sessions from 1, --repeats from 2, --dirty from 1 to 100")
    if not os.access(o.awl, os.X_OK) or not os.path.isfile(o.awl):
        ap.error(f"no awl at {o.awl}: zig build -Doptimize=ReleaseSmall, or name one")
    if not shutil.which("git"):
        ap.error("git is missing: awl has no /undo for commands without it")
    ctx, start, began, cores = Ctx(), time.monotonic(), time.time(), os.cpu_count()
    ctx.awl, ctx.repeats, ctx.sessions, ctx.seconds = os.path.abspath(o.awl), o.repeats, o.sessions, o.seconds
    ctx.late = lambda: time.monotonic() - start > o.total
    ctypes.CDLL(None).prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER: what a killed awl leaves becomes ours, to be stopped
    ctx.work, code = None, 1
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        ctx.work = os.path.realpath(tempfile.mkdtemp(prefix="awl-measure-undo-", dir=o.dir))
        ctx.home = os.path.join(ctx.work, "home")
        os.makedirs(os.path.join(ctx.home, "run"), mode=0o700)
        os.makedirs(os.path.join(ctx.home, ".config"))
        ctx.model = Model()
        ctx.bwrap = bool(shutil.which("bwrap")) and subprocess.run(["bwrap", "--unshare-user", "--unshare-pid", "--unshare-net", "--ro-bind", "/", "/", "--proc", "/proc",
                                                                    "--", "/bin/true"], capture_output=True).returncode == 0
        at_start = load()
        try:
            version = subprocess.run([ctx.awl, "--version"], capture_output=True, text=True, env=dict(GIT_ENV, HOME=ctx.home), timeout=10).stdout.strip()
        except (OSError, ValueError, subprocess.TimeoutExpired) as e:
            raise Broken(f"{o.awl} does not run: {e}") from None
        need(version.startswith("awl "), f"{o.awl} is not awl: --version says {version[:80]!r}")
        print(f"machine: {cores} cores, {first_match('/proc/cpuinfo', '^model name.*?:(.*)')}, Linux {os.uname().release}, {filesystem(ctx.work)} at {o.dir}")
        print(f"{version}; {git(ctx.work, 'version').decode().strip()}; load at the start {at_start:.2f}")
        if at_start > cores / 4:
            print(f"WARNING: a load of {at_start:.2f} on {cores} cores spoils these numbers: run it on a quiet machine")
        print("Times are in ms. n: samples; p50, p90: half, nine tenths of them took no longer (p90 from 10 samples on); max: the longest one, no percentile.")
        main(ctx, sizes, o.dirty)
        at_end = load()
        print(f"\nload at the end {at_end:.2f} (this script's own work is 1 to 3 of it); {time.monotonic() - start:.0f} s in all")
        if at_end > cores / 4 + 3:
            print(f"WARNING: a load of {at_end:.2f} on {cores} cores is more than this script makes: run it again on a quiet machine")
        code = 0
    except KeyboardInterrupt:
        print("\ninterrupted: removing what was made", file=sys.stderr)
        code = 130
    except Broken as e:
        print(f"\nFAILED, no number of this run is to be used: {e}", file=sys.stderr)
    finally:
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
        if ctx.work:
            clean(ctx.work, began)
    sys.exit(code)
