#!/usr/bin/env python3
"""Does awl send its HTTP request in small writes, and would one write be faster? (#422)

  arena/measure_http.py [AWL]        AWL: the binary, zig-out/bin/awl when not given. About a minute.

No model runs. awl reads small files for a scripted server in this process, with a short, a long and a very long
prompt, over plain HTTP and over TLS, on a kept connection and on a new one for each request. Three tables:

  1 writes  awl's write calls for one request and their sizes, from strace (runs of their own: strace slows awl down)
  2 time    the same runs without strace, as the server sees them, and awl's CPU time
  3 replay  the script itself sends one of those requests again to a second process, in awl's pieces and in one
            write, in turns, and takes the time to the reply. All of it is done again in blocks spread over the
            run, each with a new server process and connection, since those alone shift the result by some
            microseconds: only what all blocks agree on is called faster or slower. Run the script again before
            you believe it: a result counts when the next runs say the same

Run it as an ordinary user with nothing else running. It uses only 127.0.0.1, so it says nothing about a real
network card, and it changes nothing in awl: the cost of joining the pieces in awl is not in table 3, and Python's
own cost for each call is. What it could not measure is "unknown". Needs Linux; strace for table 1 and openssl for
the TLS rows. Everything is in one temporary folder, removed at the end. It stops with a message and exit code 1
when a run was not what it should be.
"""
import ctypes
import hashlib
import json
import os
import platform
import random
import re
import resource
import select
import shutil
import signal
import socket
import ssl
import statistics
import struct
import subprocess
import sys
import tempfile
import time

CASES = (("1 KB", 1_000, ""), ("1 KB + key", 1_000, "k" * 40), ("100 KB", 100_000, ""), ("1 MB", 1_000_000, ""))
TURNS, RUNS = 20, 10  # requests measured in a run (one more comes first and is left out), runs of each kind
BLOCKS, EACH = 10, 80  # of the replay: blocks, and sends of each kind in a block. By chance 10 blocks agree in 1 of 512 rows
WARM = 10  # sends of each kind at the start of a block that do not count
LIMIT = 175  # seconds, then it gives up
READ = 65536
BUF = memoryview(bytearray(b"-") * (4 << 20))  # what awl sends goes here, written once so that no page is new when timed
FLAGS = socket.MSG_DONTWAIT | socket.MSG_NOSIGNAL  # awl's, for each write
now = time.perf_counter_ns
libc = ctypes.CDLL(None, use_errno=True)


class Bad(Exception):
    """A run that was not what it should be: its numbers would mean nothing."""


def need(ok, what):
    if not ok:
        raise Bad(what)


def us(ns):
    return f"{ns / 1000:.0f}" if ns >= 99_500 else f"{ns / 1000:.1f}"


def signed(ns):
    return f"{round(ns / 1000, 1) + 0.0:+.1f}"


def table(head, rows):
    rows = [head] + [[str(c) for c in r] for r in rows]
    wide = [max(len(r[i]) for r in rows) for i in range(len(head))]
    for r in rows:
        print("  " + "  ".join(c.ljust(w) if i < 2 else c.rjust(w) for i, (c, w) in enumerate(zip(r, wide))).rstrip())
    print()


# ---- the machine ----

def machine():
    cpu = "unknown"
    try:
        cpu = re.search(r"^(?:model name|Model)\s*:\s*(.+)$", open("/proc/cpuinfo").read(), re.M).group(1)
    except (OSError, AttributeError):
        pass
    return f"{os.cpu_count()} cores, {cpu}, Linux {platform.release()}"


def busy():
    """CPU seconds the machine has used, and those of this script and of what it started and waited for."""
    f = [int(x) for x in open("/proc/stat").readline().split()[1:9]]
    mine = sum(r.ru_utime + r.ru_stime for r in map(resource.getrusage, (resource.RUSAGE_SELF, resource.RUSAGE_CHILDREN)))
    return (sum(f) - f[3] - f[4]) / os.sysconf("SC_CLK_TCK"), mine


# ---- processes: whatever happens, none is left ----

def adopted():
    libc.prctl(1, signal.SIGKILL, 0, 0, 0)  # PR_SET_PDEATHSIG: it dies with this script, even when that is killed


def children():
    out = []
    for p in filter(str.isdigit, os.listdir("/proc")):
        try:
            if int(open(f"/proc/{p}/stat").read().rsplit(")", 1)[1].split()[1]) == os.getpid():
                out.append(int(p))
        except (OSError, IndexError):
            pass
    return out


def end_children():
    """This script is the subreaper: what a killed child leaves becomes its child, so this ends them all."""
    for _ in range(200):
        left = children()
        if not left:
            return
        for p in left:
            try:
                os.kill(p, signal.SIGKILL)
                os.waitpid(p, 0)
            except (ProcessLookupError, ChildProcessError):
                pass
    print("could not end: " + " ".join(map(str, children())), file=sys.stderr)


# ---- the scripted server awl talks to ----

class Wire:
    """One connection from awl. Notes time and size of each recv, and does little else until the last byte is there: the
    time between them is to be awl's. Takes TLS off itself, to see the bytes as they came."""

    def __init__(self, sock, ctx):
        self.s, self.raw, self.tls = sock, 0, None
        sock.settimeout(20)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        if ctx:
            self.i, self.o = ssl.MemoryBIO(), ssl.MemoryBIO()
            self.tls = ctx.wrap_bio(self.i, self.o, server_side=True)
            while True:
                try:
                    self.tls.do_handshake()
                    break
                except ssl.SSLWantReadError:
                    self.out()
                    # one record and no more: what follows the handshake is the request
                    head = self.exactly(5)
                    self.i.write(head + self.exactly(head[3] << 8 | head[4]))
            self.out()
            need(self.tls.version() == "TLSv1.3", f"awl speaks {self.tls.version()}: teach this script its record sizes")

    def exactly(self, n):
        d = whole(self.s, n, "awl closed the connection during the TLS handshake")
        self.raw += n
        return d

    def out(self):
        if self.o.pending:
            self.s.sendall(self.o.read())

    def open(self, d):
        self.i.write(d)
        out = []
        while True:
            try:
                out.append(self.tls.read(READ))
            except (ssl.SSLWantReadError, ssl.SSLZeroReturnError):
                out.append(b"")
            if not out[-1]:
                return b"".join(out)

    def request(self):
        """The next request's bytes and its recvs, or None when awl closed the connection."""
        recvs, n, end = [], 0, None  # end: the request's length without TLS
        plain, opened, at, inside = b"", 0, 0, 0  # TLS: opened up to here, records seen up to here, bytes in those
        while end is None or (inside if self.tls else n) < end:
            need(n < len(BUF), "a request larger than this script's buffer")
            k = self.s.recv_into(BUF[n:n + READ])
            recvs.append((now(), k))
            if not k:
                need(not (plain if self.tls else n), "awl closed the connection in the middle of a request")
                return None
            n += k
            self.raw += k
            while self.tls and at + 5 <= n and (to := at + 5 + (BUF[at + 3] << 8 | BUF[at + 4])) <= n:
                inside += to - at - 22  # a record's header, type and tag
                at = to
                if end is None:  # only the first is opened now, for the length; the rest when all is there
                    plain += self.open(BUF[opened:at])
                    opened, end = at, length(plain)
            if not self.tls and end is None:
                end = length(bytes(BUF[:min(n, 4096)]))
        need(not self.tls or at == n, "awl sent more than the request says")
        got = plain + self.open(BUF[opened:n]) if self.tls else bytes(BUF[:n])
        need(len(got) == end, f"awl sent {len(got)} bytes for a request that says {end}")
        return got, recvs

    def send(self, d):
        if self.tls:
            self.tls.write(d)
            self.out()
        else:
            self.s.sendall(d)


def length(got):
    """The whole length of the request that starts like this, None while its head is not complete."""
    h = got.find(b"\r\n\r\n")
    if h < 0:
        return None
    m = re.search(rb"\r\nContent-Length: (\d+)\r\n", got[:h + 2])
    return h + 4 + (int(m.group(1)) if m else 0)


def reply(turn, last, size, keep):
    """A streamed answer: read the next small file, or, after the last, a word."""
    if turn == last:
        delta, why = {"content": "done"}, "stop"
    else:
        call = {"name": "read", "arguments": json.dumps({"path": f"f{turn}.txt"})}
        delta, why = {"tool_calls": [{"index": 0, "id": f"c{turn}", "type": "function", "function": call}]}, "tool_calls"
    one = {"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "scripted"}
    out = [dict(one, choices=[{"index": 0, "delta": delta, "finish_reason": None}]),
           dict(one, choices=[{"index": 0, "delta": {}, "finish_reason": why}]),
           dict(one, choices=[], usage={"prompt_tokens": size // 4, "completion_tokens": 9, "total_tokens": size // 4 + 9})]
    body = b"".join(b"data: " + json.dumps(e).encode() + b"\n\n" for e in out) + b"data: [DONE]\n\n"
    return http(b"text/event-stream", body, keep)


def http(kind, body, keep):
    return (b"HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: %s\r\n\r\n"
            % (kind, len(body), b"keep-alive" if keep else b"close")) + body


def cpu_ns(pid):
    """The CPU time of all threads of another process, to the nanosecond (its CPU clock, clock_getcpuclockid(3))."""
    return time.clock_gettime_ns((~pid << 3) | 2)


def reap():
    """What awl's own helpers left behind became this script's children (see end_children): the ended ones go here."""
    try:
        while os.waitpid(-1, os.WNOHANG)[0]:
            pass
    except ChildProcessError:
        pass


def run(d, awl, ctx, case, keep, traced):
    """One awl -> what came for each model request (the first one too), and the lines strace wrote."""
    name, size, key = case
    turns = 3 if traced else TURNS
    trace = os.path.join(d, "trace")
    line = "The quick brown fox says \"jump\" over the lazy dog.\n"
    prompt = (line * (size // len(line) + 1))[:size]
    with open(os.path.join(d, "prompt"), "w") as f:
        f.write(prompt)
    lis = socket.create_server(("127.0.0.1", 0))
    port = lis.getsockname()[1]
    env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "LANG": "C.UTF-8", "HOME": d + "/home", "XDG_CONFIG_HOME": d + "/config",
           "XDG_STATE_HOME": d + "/state", "XDG_CACHE_HOME": d + "/cache", "TMPDIR": d + "/tmp", "AWL_CTX": "4000000",
           "AWL_MAX_STEPS": "100", "AWL_URL": f"https://localhost:{port}" if ctx else f"http://127.0.0.1:{port}"}
    if ctx:
        env["AWL_CA_FILE"] = d + "/cert.pem"
    if key:
        env["AWL_KEY"] = key
    # --typed: the prompt on stdin, since an argument holds 128 KB at most
    argv = [awl, "--typed"]
    if traced:
        calls = "trace=read,readv,recvfrom,recvmsg,write,writev,sendto,sendmsg,sendmmsg,sendfile"
        argv = ["strace", "-yy", "-s", "0", "-e", "signal=none", "-e", calls, "-o", trace] + argv
    seen, conns = [], 0
    with lis, open(d + "/prompt", "r+") as i, open(d + "/out", "w+") as o, open(d + "/err", "w+") as e:
        p = subprocess.Popen(argv, stdin=i, stdout=o, stderr=e, cwd=d + "/work", env=env, preexec_fn=adopted)
        pidfd = os.pidfd_open(p.pid)
        try:
            while True:
                ready = select.select([lis, pidfd], [], [], 20)[0]
                need(ready, f"awl did nothing for 20 seconds ({name})")
                if lis not in ready:
                    break
                sock, _ = lis.accept()
                conns += 1
                with sock:
                    w = Wire(sock, ctx)
                    while (got := w.request()) is not None:
                        data, recvs = got
                        if not data.startswith(b"POST /v1/chat/completions "):
                            need(data.startswith(b"GET "), f"an unexpected request: {data[:60]!r}")
                            w.send(http(b"application/json", b'{"object":"list","data":[{"id":"scripted"}]}', keep))
                        else:
                            cpu = 0 if traced else cpu_ns(p.pid)
                            w.send(reply(len(seen), turns, len(data), keep))
                            seen.append({"data": data, "recvs": recvs, "cpu": cpu, "port": sock.getpeername()[1],
                                         "conn": conns, "first": recvs[0][0], "last": recvs[-1][0], "sent": now(), "raw": 0})
                            seen[-1]["raw"] = w.raw
                        if not keep:
                            break
        finally:
            os.close(pidfd)
        _, status, used = os.wait4(p.pid, 0)
        p.returncode = os.waitstatus_to_exitcode(status)
        reap()
        o.seek(0)
        e.seek(0)
        out, err = o.read(), e.read()
    need(p.returncode == 0 and out.strip() == "done", f"awl ended with {p.returncode}: {out[-200:]!r} {err[-500:]!r}")
    need(len(seen) == turns + 1, f"{len(seen)} model requests came, not {turns + 1}")
    n = len({s["conn"] for s in seen})
    need(n == (1 if keep else turns + 1), f"{len(seen)} requests came on {n} connections, keep={keep}")
    for k, s in enumerate(seen):
        head, body = s["data"].split(b"\r\n\r\n", 1)
        msgs = json.loads(body)["messages"]
        need(sum(m["role"] == "tool" and f"file {j}\n" in m["content"] for j, m in enumerate([m for m in msgs if m["role"] == "tool"])) == k,
             f"request {k + 1} does not hold the {k} files awl was asked to read")
        need(any(prompt.strip() in str(m["content"]) for m in msgs if m["role"] == "user"), "the prompt did not come whole")
        need((b"\r\nAuthorization: Bearer k" in head) == bool(key), "the key is not as this row says")
    if not traced:
        whole = (used.ru_utime + used.ru_stime) * 1e9
        need(0 < seen[-1]["cpu"] <= whole * 1.02 + 1e6, f"awl's CPU clock says {seen[-1]['cpu']} ns, the kernel's count at its end {whole:.0f}")
        return seen, []
    return seen, [ln for ln in open(trace) if f"->127.0.0.1:{port}]" in ln]


def pieces(lines, seen, tls):
    """strace's lines -> for each model request, the sizes awl wrote; and the calls that wrote less than asked or nothing."""
    by, short = {}, 0
    for ln in lines:
        m = re.match(r"(\w+)\(\d+<TCP:\[127\.0\.0\.1:(\d+)->[^]]*\]>, (.*)\) += (-?\d+)", ln)
        need(m, f"a line of strace this script cannot read: {ln!r}")
        call, port, args, n = m.group(1), int(m.group(2)), m.group(3), int(m.group(4))
        groups = by.setdefault(port, [[]])
        if call in ("read", "readv", "recvfrom", "recvmsg"):
            if n > 0 and groups[-1]:
                groups.append([])
            continue
        need(call == "sendto", f"awl now sends with {call}: teach this script how much it asked for")
        asked = int(args.split(", ")[1])
        short += n < asked
        if n > 0:
            groups[-1].append(n)
    out = []
    for port in dict.fromkeys(s["port"] for s in seen):
        groups = [g for g in by.get(port, []) if g]
        mine = [s for s in seen if s["port"] == port]
        need(sum(map(sum, groups)) == mine[-1]["raw"], f"strace saw awl write {sum(map(sum, groups))} bytes, the server got {mine[-1]['raw']}")
        out += groups[-len(mine):]  # before them: the model list, a TLS handshake
        if not tls:
            for g, s in zip(out[-len(mine):], mine):
                need(sum(g) == len(s["data"]), f"awl wrote {sum(g)} bytes for a request of {len(s['data'])}")
    return out, short


# ---- the replay ----

def sink(lis, total):
    """The second process: takes `total` bytes, answers at once, then says what it got and how."""
    buf = memoryview(bytearray(total))
    while True:
        c, _ = lis.accept()
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        while True:
            at = first = 0
            while at < total and (k := c.recv_into(buf[at:at + READ])):
                last = now()
                first = first or last
                at += k
            if at < total:
                break
            c.sendall(b"r" * 100)
            c.sendall(hashlib.sha256(buf).digest() + struct.pack("<Q", last - first))
        c.close()


def whole(c, n, gone="the replay's server is gone"):
    b = b""
    while len(b) < n:
        d = c.recv(n - len(b))
        need(d, gone)
        b += d
    return b


def rest(c, x, n):
    """After a write that took only n bytes of x: as awl does it (sendAll in src/http.zig), waiting when the socket is full."""
    while n < len(x):
        x = memoryview(x)[n:]
        try:
            n = c.send(x, FLAGS)
        except BlockingIOError:
            select.select([], [c], [])
            n = 0


def replay(data, sizes, keep):
    """One block -> for "pieces", "one" and "same" (one write again): the medians of ns to the reply, ns of CPU to send,
    and ns from the first byte to the last at the server."""
    # a copy for each kind, used by it alone: bytes that were sent more often than others go out faster
    copies = [memoryview(bytearray(data)) for _ in range(3)]
    random.shuffle(copies)  # nor is it always the same one that is made last
    cuts, at = [], 0
    for n in sizes:
        cuts.append(copies[0][at:at + n])
        at += n
    need(b"".join(cuts) == data, "the pieces are not the request")
    want = hashlib.sha256(data).digest()
    kinds = {"pieces": cuts, "one": [copies[1]], "same": [copies[2]]}
    lis = socket.create_server(("127.0.0.1", 0))
    addr = lis.getsockname()
    pid = os.fork()
    if pid == 0:
        try:
            for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(s, signal.SIG_DFL)
            adopted()
            sink(lis, len(data))
        finally:
            os._exit(1)
    lis.close()
    got = {k: [] for k in kinds}
    c = None
    order = list(kinds)
    for i in range(WARM + EACH):
        random.shuffle(order)  # what was sent just before shifts the time of the next one
        for k in order:
            if c is None or not keep:
                if c:
                    c.close()
                # no timeout on this socket: Python would poll before each send, which awl does not. The alarm ends a hang
                c = socket.create_connection(addr)
                c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            time.sleep(0.0003)  # as between awl's requests, the server waits in recv
            cpu, t = time.thread_time_ns(), now()
            for x in kinds[k]:
                try:
                    n = c.send(x, FLAGS)
                except BlockingIOError:
                    n = 0
                if n < len(x):
                    rest(c, x, n)
            spent = time.thread_time_ns() - cpu
            need(c.recv(100, socket.MSG_WAITALL) == b"r" * 100, "the replay's server gave no reply")
            t = now() - t
            tail = whole(c, 40)
            need(tail[:32] == want, f"the bytes changed on the way ({k})")
            if i >= WARM:
                got[k].append((t, spent, *struct.unpack("<Q", tail[32:])))
    c.close()
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
    return {k: [statistics.median(x) for x in zip(*got[k])] for k in kinds}


def compare(blocks, i):
    """What one write saved: the median of the blocks, the lowest and highest, and whether they agree."""
    d = [b["pieces"][i] - b["one"][i] for b in blocks]
    same = [b["one"][i] - b["same"][i] for b in blocks]
    says = "no" if min(d) <= 0 <= max(d) else "unclear" if not min(same) <= 0 <= max(same) else "faster" if min(d) > 0 else "slower"
    return [signed(statistics.median(d)), f"{signed(min(d))} {signed(max(d))}", f"{signed(min(same))} {signed(max(same))}", says]


# ---- all of it ----

def certificate(d):
    if not shutil.which("openssl"):
        return None
    r = subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout",
                        d + "/key.pem", "-out", d + "/cert.pem", "-days", "2", "-subj", "/CN=localhost", "-addext",
                        "subjectAltName=DNS:localhost"], capture_output=True, text=True, preexec_fn=adopted)
    need(r.returncode == 0, f"openssl made no certificate: {r.stderr[-300:]}")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(d + "/cert.pem", d + "/key.pem")
    return ctx


def can_trace(d):
    if not shutil.which("strace"):
        return "strace is not installed"
    r = subprocess.run(["strace", "-yy", "-o", d + "/trace", "true"], capture_output=True, text=True, preexec_fn=adopted)
    return "" if r.returncode == 0 else f"strace does not work here ({r.stderr.strip()[-100:]})"


def spread(xs):
    lo, hi = min(xs), max(xs)
    return str(lo) if lo == hi else f"{lo}-{hi}"


def measure(d, awl):
    for x in ("home", "config", "state", "cache", "tmp", "work"):
        os.mkdir(os.path.join(d, x))
    for i in range(TURNS):
        with open(f"{d}/work/f{i}.txt", "w") as f:
            f.write(f"file {i}\n")
    tls, no_trace = certificate(d), can_trace(d)
    if no_trace:
        print(f"{no_trace}: awl's write calls are unknown. Table 3 then sends the pieces the server received, and pieces\n"
              "that arrived together are one there, so awl may have written more. A request larger than one read is left\n"
              "out of it: there the server cuts what awl wrote at once.\n")
    if not tls:
        print("openssl is not installed: no certificate, so all about TLS is unknown.\n")
    kinds = [(c, ctx, keep) for ctx in (None, tls)[:2 if tls else 1] for c in CASES for keep in (True, False)]
    names = [((f"TLS {c[0]}" if ctx else c[0]), "kept" if keep else "new") for c, ctx, keep in kinds]
    writes, times, again = [], [], []
    for (case, ctx, keep), who in zip(kinds, names):
        if no_trace:
            writes.append([*who, "unknown", "unknown", "unknown", "unknown"])
            continue
        seen, lines = run(d, awl, ctx, case, keep, True)
        got, short = pieces(lines, seen, bool(ctx))
        g = got[-1]
        # over TLS the content does not matter to a socket: random bytes of the same sizes
        g3 = g[1:] if ctx and not keep else g
        need(g3 is g or g[0] < 200, f"the end of the TLS handshake is not a write of its own: {g[:3]}")
        again.append((os.urandom(sum(g3)) if ctx else seen[-1]["data"], g3))
        shown = " ".join(map(str, g)) if len(g) <= 12 else f"{' '.join(map(str, g[:6]))} ... {' '.join(map(str, g[-2:]))}"
        writes.append([*who, sum(g), spread([len(x) for x in got[1:]]), short, shown])
    print("1 writes: what awl writes to the socket for one request\n"
          "  prompt: its size, and \"+ key\" with AWL_KEY set. conn: kept, or new for each request. bytes: on the wire,\n"
          "  of the last request. writes: calls that sent something. short: calls in the whole run that sent less than\n"
          "  asked, or nothing because the socket was full. sizes: of the last request's writes, in order\n"
          "  (over TLS on a new connection the first is the end of the handshake; table 3 leaves it out)\n")
    table(["prompt", "conn", "bytes", "writes", "short", "sizes"], writes)

    per = {w: [] for w in names}
    for _ in range(RUNS):  # one run of each kind in turn, so that a busy moment does not hit one kind alone
        for (case, ctx, keep), who in zip(kinds, names):
            seen, _ = run(d, awl, ctx, case, keep, False)
            per[who] += [dict(s, turn=s["cpu"] - before["cpu"]) for before, s in zip(seen, seen[1:])]
    for who in names:
        s = per[who]
        span = sorted(x["last"] - x["first"] for x in s)
        times.append([*who, len(s), f"{statistics.median(len(x['recvs']) for x in s):.0f}", us(statistics.median(span)), us(span[len(s) * 9 // 10]),
                      us(statistics.median(x["sent"] - x["last"] for x in s)), us(statistics.median(x["turn"] for x in s))])
        if no_trace:
            most = max(s, key=lambda x: len(x["recvs"]))
            sizes = [n for _, n in most["recvs"] if n]
            again.append((os.urandom(sum(sizes)) if who[0].startswith("TLS") else most["data"], sizes if sum(sizes) <= READ else []))
    print("2 time: at the scripted server, in microseconds, medians of n requests\n"
          "  recvs: how many reads one request took. A read takes what is there, at most 64 KB, so it can hold several of\n"
          "  awl's writes: at 1 KB this and the next column depend on how fast the server wakes. On a new connection awl\n"
          "  writes while the server still accepts it (over TLS: ends the handshake), so both come out too low there.\n"
          "  first-last: from the first of those reads to the last, and the 90th percentile; the server's copying out of\n"
          "  the socket is in it.\n"
          "  reply: from the last byte until this script's answer is sent; that is the script's own work.\n"
          "  awl CPU: awl's CPU time for one turn, from one request sent to the next: the reply read, a small file\n"
          "  read, the request built and sent (over TLS on a new connection: with the handshake)\n")
    table(["prompt", "conn", "n", "recvs", "first-last", "90%", "reply", "awl CPU"], times)

    blocks = [[] for _ in names]
    for _ in range(BLOCKS):  # a block of each row in turn, so that a row's blocks are spread over the time this takes
        for (data, sizes), who, b in zip(again, names, blocks):
            if len(sizes) > 1:
                b.append(replay(data, sizes, who[1] == "kept"))
    reply_, cpu = [], []
    for who, (_, sizes), b in zip(names, again, blocks):
        if not b:
            none = [1, "one write already"] if sizes else ["unknown", "unknown"]
            reply_.append([*who, *none] + [""] * 6)
            cpu.append([*who, *none] + [""] * 5)
            continue
        first_last, before, spent = (us(statistics.median(x["pieces"][i] for x in b)) for i in (2, 0, 1))
        after, spent_one = (us(statistics.median(x["one"][i] for x in b)) for i in (0, 1))
        reply_.append([*who, len(sizes), first_last, before, after, *compare(b, 0)])
        cpu.append([*who, len(sizes), spent, spent_one, *compare(b, 1)])
    print(f"3 replay: one request of awl's sent by this script, in microseconds, medians of {BLOCKS} blocks of {EACH} sends of each\n"
          "  kind. A block has its own server process and, when kept, its own connection.\n"
          "  first-last: at the server when sent in pieces, as in table 2 (another server, and another sender).\n"
          "  pieces, one: from the first write until the reply is there, in awl's pieces and in one write. saved: the\n"
          "  median of the blocks' differences, + when one write is faster; it need not be \"pieces\" less \"one\". blocks:\n"
          "  the lowest and the highest of those differences. same: those two for one write against one write, each kind\n"
          "  from its own copy of the bytes: chance alone. repeats: \"faster\" or \"slower\" when all blocks agree, else\n"
          "  \"no\"; \"unclear\" when all blocks of \"same\" agree too. The server checked the hash of every request: the\n"
          "  bytes are the same. What joining would cost in awl is not in it, and \"saved\" is no upper bound: a sender\n"
          "  that is not Python can come out differently, most of all at 1 MB. Over TLS awl encrypts between two writes\n"
          "  and this script does not, so awl's pieces lie further apart\n")
    table(["prompt", "conn", "writes", "first-last", "pieces", "one", "saved", "blocks", "same", "repeats"], reply_)
    print("  The sender's CPU time for the writes alone, the same way. Python's own work for each call is in it, so at\n"
          "  1 KB awl would probably save somewhat less\n")
    table(["prompt", "conn", "writes", "pieces", "one", "saved", "blocks", "same", "repeats"], cpu)


def main():
    if len(sys.argv) > 2 or (len(sys.argv) == 2 and sys.argv[1].startswith("-")):
        print(__doc__.strip())
        return 0 if sys.argv[1] in ("-h", "--help") else 2
    here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    awl = os.path.abspath(sys.argv[1]) if len(sys.argv) == 2 else os.path.join(here, "zig-out/bin/awl")
    if not os.access(awl, os.X_OK) or os.path.isdir(awl):
        print(f"no awl at {awl}: build it with `zig build`, or name it", file=sys.stderr)
        return 2

    def stop(sig, _):
        raise SystemExit(128 + sig)

    def late(*_):
        raise Bad(f"not done after {LIMIT} seconds: the machine is too busy or too slow for this")

    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, stop)
    signal.signal(signal.SIGALRM, late)
    signal.alarm(LIMIT)
    libc.prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER
    sys.stdout.reconfigure(line_buffering=True)
    d = tempfile.mkdtemp(prefix="awl-measure-http-")
    cores = os.cpu_count()
    try:
        load, began, t = os.getloadavg()[0], busy(), time.monotonic()
        version = subprocess.run([awl, "--version"], capture_output=True, text=True, env={}, preexec_fn=adopted).stdout.strip()
        need(version.startswith("awl "), f"{awl} is not awl: --version says {version[:80]!r}")
        print(f"{version} ({awl})\n{machine()}\nload at the start: {load:.2f}\n")
        if load > cores / 4:
            print("WARNING: the machine was busy just before. The last lines say whether it was during the run\n")
        measure(d, awl)
        took, ended = time.monotonic() - t, busy()
        others = max(0.0, ended[0] - began[0] - (ended[1] - began[1])) / took
        print(f"load at the end: {os.getloadavg()[0]:.2f} (this script's own work is in it); other programs used {others:.2f} of {cores} cores "
              f"meanwhile; {took:.0f} seconds")
        if others > cores / 20:
            print("WARNING: other programs were at work: these numbers do not count, run it again on a quiet machine")
        return 0
    except Bad as e:
        print(f"FAILED: {e}", file=sys.stderr)
        return 1
    except BrokenPipeError:
        out = select.poll()
        out.register(1, 0)
        if not out.poll(0):
            raise  # not from printing: awl or the replay's server went away
        os.dup2(os.open(os.devnull, os.O_WRONLY), 1)  # nobody reads on (| head): no message, and none when Python ends
        return 128 + signal.SIGPIPE
    finally:
        signal.alarm(0)
        for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(s, signal.SIG_IGN)
        end_children()
        shutil.rmtree(d, ignore_errors=True)
        if os.path.exists(d):
            print(f"could not remove {d}", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
