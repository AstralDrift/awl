# blood-net: Blood networking for the awl port (probe results)

Toolchain: `blood 0.0.19`. Packages fetched by `blood pkg` come from tag v0.0.19 (commit 2d107f1) into
`~/.cache/blood/pkgs/<hash>/`; the clone at /home/user/anomalyco/blood is a later commit, so for `pkg/http`,
`pkg/tls`, `pkg/tls/io` trust `blood map --sig` / `blood show` inside a project over the clone's sources.
Every snippet below was compiled and run unless marked UNVERIFIED. Probe projects (kept):
`/tmp/claude-0/s/888852506525/scratchpad/probes/blood-net/net1` (pkg/http HttpStream), `net2` (hand-rolled client, the recommended core), `net3` (json/enc/crypto tests),
`net4` (own DNS resolver), `net5` (pkg/http timeouts, ClientFetch, tasks). Test certificates and helper servers: `/tmp/claude-0/s/888852506525/scratchpad/probes/blood-net/srv`.
Servers used: awl's own `tests/fake_sse.py` (plain and `--cert/--key`, python ssl), `openssl s_server`.

## 0. Verdict

- Everything awl's network layer does can be done in Blood **on one thread** with `std.sys.Net` + `std.sys.Poll` +
  `std.sys.Signals` + `tls.io` (pkg/tls/io). A complete working core (465 lines, section 4) does: non-blocking connect with
  timeout, TLS 1.3 handshake, request write, incremental chunked/length/close-delimited body, SSE lines as they arrive,
  keep-alive reuse, idle timeout, Ctrl-C (signalfd in the same poll), stdin readiness in the same poll, mid-stream cancel.
- `pkg/http`'s `HttpStream` also streams incrementally and is far less code, but it cannot replace awl's http.zig:
  it always sends `Connection: close` (no keep-alive: awl's "21 turns on one connection" e2e checks fail), its waits
  cannot include other fds (tty, signalfd) so a responsive UI needs threads (`std.tasks.PoolTasks`), and it reloads the
  system CA bundle on every connect. **Recommendation: port http.zig/tls.zig by hand on `tls.io`, as in section 4.**
- Differences from the Zig awl that the port must live with (details in section 9, Blockers):
  TLS 1.3 only; a certificate that says `CA:TRUE` is refused as a server (leaf) certificate, which is exactly the
  certificate tests/e2e.sh generates; no TCP_QUICKACK in std (one `setsockopt` FFI symbol fixes it, verified);
  error names differ (`CertError.UnknownIssuer`, not `TlsCertificateNotVerified`); `std.json` derive refuses `101.0`
  and `null` for a `u64`.

## 1. What awl does (from src/dns.zig, tls.zig, http.zig, llm.zig, auth.zig, tests)

- **Resolver (dns.zig)**: own code, no libc. `localhost` and dotted IPv4 pass through; else `/etc/hosts` (case-insensitive,
  `#` comments), then one A query over UDP to each of the first 3 `nameserver`s in `/etc/resolv.conf`, 2 s each via poll.
  IPv4 only. Compressed names and CNAME-before-A handled. Not interruptible by Ctrl-C.
- **TCP (http.zig connect)**: `socket(AF_INET, STREAM|CLOEXEC)`, non-blocking connect awaited with poll, 15 s
  (`connect_ms`), interruptible by Ctrl-C; then blocking mode again, `TCP_NODELAY`.
- **The one wait (`http.waitFor`)**: `poll` on 5 fds: the socket, `sys.sigfd` (signalfd for SIGINT -> `error.Cancel`),
  the key fd (tty; keys are handled inside the wait by a hook `sys.keyTick`), an X11/"copy on select" event fd, the
  SIGWINCH fd. It wakes in slices of `sys.tick_ms` to let the UI redraw (`sys.maybeTick`). This is how the UI stays live
  during a request, on one thread.
- **TLS (tls.zig)**: Zig `std.crypto.tls.Client` over the raw socket; one global client. CA bundle once per process:
  `AWL_CA_FILE`, else the first of `/etc/ssl/certs/ca-certificates.crt`, `/etc/pki/tls/certs/ca-bundle.crt`,
  `/etc/ssl/ca-bundle.pem`, `/etc/ssl/cert.pem`. No `SSL_CERT_FILE`. Unparsable certificates are skipped. SNI/host =
  URL host without port. `allow_truncation_attacks = true` (a TCP EOF without close_notify is an ordinary end: HTTP
  frames the body). Errors: `detail` = Zig error name (e2e greps `TlsCertificateNotVerified`, and `*TLS*|*CA*` for a
  missing bundle: "no CA bundle found (set AWL_CA_FILE)", "the CA bundle could not be read"). `TCP_QUICKACK` before each
  read (`sys.quickAck`): without it keep-alive turns cost 40 ms each (e2e: 21 turns < 400 ms, plain and TLS).
- **HTTP/1.1 (http.zig)**: request head `METHOD base+path HTTP/1.1`, `Host` (with port unless default), `User-Agent: awl`,
  `Accept` (`text/event-stream` for POST, `*/*` GET, `application/json` for quota API), `Content-Type: application/json`,
  `Content-Length`, `Connection: keep-alive|close`, optional extra header lines, `Authorization: Bearer KEY` (any length).
  Body written from segments. Response: 16 KB buffer, status, headers read: transfer-encoding chunked, content-length,
  connection close, content-type html, retry-after-ms / retry-after (seconds, decimals), location. Body: chunked (with
  chunk extensions, trailers), content-length, or until close. `nextLine()` gives body lines. `reusable()` decides keep-alive.
- **Streaming (llm.zig)**: POST `/chat/completions`, SSE: lines starting `data:`; `[DONE]` ends (then drains the body's
  end for at most 250 ms so the connection can be kept); other lines (comments `: ...`, blank) ignored; each event is
  JSON parsed with unknown fields ignored. Non-200: body read into an error (`HTTP 429: ...`), `Retry-After` kept.
  Kept connection: reused when same host/port/tls, idle < 30 s, and `poll(fd, 0)` shows nothing readable; a stale kept
  connection that fails before any response byte is retried once on a new connection. Stopping a reply early = closing
  (`shutdown` + close) the socket.
- **Timeouts**: connect 15 s; idle `AWL_TIMEOUT` (default 600 s, < 0 forever) per read; no total timeout.
- **Not there**: no proxy support (no HTTPS_PROXY), no gzip/`Accept-Encoding`, no HTTP/2, no IPv6, no redirects in the
  model client (`location` is for the fetch tool), no client certificates.
- **auth.zig**: key = `AWL_KEY`, or `AWL_KEY_CMD` (a shell command printing a token, refetched before expiry / on 401),
  or the local gateway key for 127.x. No crypto. base64 is used only by image.zig (data URLs, standard alphabet with
  padding); "sha256" appears only as a docker image id string check. So: base64 encode needed; sha256/hex not needed
  by the network code (both exist in std anyway, section 7).
- **e2e https**: `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes ... -subj /CN=localhost
  -addext subjectAltName=DNS:localhost -days 2`; served by python `ssl.PROTOCOL_TLS_SERVER`; `AWL_URL=https://localhost:$PORT
  AWL_CA_FILE=c.pem`. Also: `AWL_CA_FILE=/nonexistent` must fail with *TLS* or *CA* in the message; no AWL_CA_FILE must
  fail with `TlsCertificateNotVerified`, exit 2.

## 2. Manifest lines

Hand-rolled client (section 4), `package.blood`:

```blood
Package {
    name: "net2"
    version: "0.1.0"
    entry: "net2.main"
    ffi: Ffi { symbols: ["setsockopt"] }     // only for TCP_QUICKACK; drop it and the extern service to stay FFI-free
    deps: [
        Dep { name: "tls", source: .Blood, caps: [.Fs] }
        Dep { name: "tls.io", source: .Blood, caps: [.Fs, .Net] }
    ]
}
```

Then `blood pkg lock` (prints `pkg: 2 verified dependencies`). No `grants` are needed because both are direct deps.
`main` gets std host services by listing them in `needs` (auto-wired default layers) or by `provide { std.sys.Host }`.

pkg/http (sections 3, 8). `http.tls.Live` lives in a separate package named `http.tls`; without it
`http.tls.Live is not bound; did you mean http.Client.Live ...`:

```blood
    deps: [
        Dep { name: "http", source: .Blood, caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }
        Dep { name: "http.tls", source: .Blood, caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }
    ]
    grants: [
        Grant { via: ["http", "schedule"], caps: [.Clock] }
        Grant { via: ["http", "tls"], caps: [.Fs] }
        Grant { via: ["http", "tls.io"], caps: [.Fs, .Net] }
    ]
```

(`blood pkg add http` prints exactly these lines and modifies nothing; paste them, then `blood pkg lock` ->
`pkg: 5 verified dependencies`.) First `blood build` with pkg/http took 19 s; with only tls + tls.io a few seconds.
Binaries: net2 1.5 MB, net5 (pkg/http + tasks) 1.8 MB, dynamically linked against libc.so.6 (`ldd`), not static.

## 3. std.sys signatures used (from `blood show`, v0.0.19)

```text
service std.sys.Net (default std.sys.Net.Live, shareable):
  socket(family: std.sys.IpFamily, kind: std.sys.SockKind) -> std.os.Fd fails { std.sys.IoError }      // .V4/.V6, .Stream/.Datagram
  connect(addr: std.sys.SocketAddr, timeout: Option<std.os.Timespec>) -> std.os.Fd                      // blocking socket, TCP_NODELAY set
  connect_start(addr: std.sys.SocketAddr) -> std.os.TcpConnectStart                                     // non-blocking; Connected { fd } | InProgress { fd }
  connect_finish(fd: std.os.Fd)                    // after writable: checks SO_ERROR, sets TCP_NODELAY, stays non-blocking
  set_nonblocking(fd: std.os.Fd, on: bool)
  send(fd, bytes: [u8])                            // writes all (blocking sockets)
  send_from(fd, tx: std.bytes.Bytes, from: u64) -> u64     // one write; fails IoKind.WouldBlock when the buffer is full
  recv_upto(fd, mut into: std.bytes.Bytes, max_bytes: u64) -> u64   // appends; 0 = peer closed; WouldBlock on non-blocking
  std.sys.Net.recv(fd, mut into) -> u64            // helper
  readable(fd) -> u64                              // bytes a recv would return now
  shutdown_write(fd); close(move fd) fails; std.sys.Net.close_quiet(move fd)
  send_to(fd, addr: std.sys.SocketAddr, bytes: [u8]) -> u64          // UDP
  recv_from(fd, mut into: std.bytes.Bytes, max: u64) -> std.sys.DatagramInfo { addr, len }
  (all fail { std.sys.IoError { kind: std.sys.IoKind, path: str } }; IoKind: NotFound Denied Exists NotDir IsDir Invalid
   Other { code: i32 } NotEmpty TimedOut BrokenPipe UnexpectedEof WouldBlock; "$kind" prints strerror text, e.g. "Connection refused")
std.sys.SocketAddr: .parse_ip(ip: str, port: u16) fails { std.Malformed }, .parse("1.2.3.4:53"), .v4(Ipv4Addr, port), .localhost(port), .text()
std.sys.Ipv4Addr: .parse(str) fails { std.Malformed }, .from_octets([u8; 4]), .octets() -> [u8; 4], .text()

service std.sys.Poll (default Live = epoll on Linux):
  open() -> std.sys.Poller
  register(mut p, fd: i32, token: std.sys.Token, interest: std.sys.Interest)     // raw fd: stdin is 0
  modify(mut p, fd: i32, token, interest); deregister(mut p, fd: i32)
  std.sys.Poll.register_fd / modify_fd / deregister_fd take a std.os.BorrowedFd
  wait(mut p, mut out: Vec<std.sys.PollEvent>, timeout_ns: Option<u64>) -> u64   // clears+refills out; 0 on timeout or signal
  close(mut p)
std.sys.Token { raw: u64 }; std.sys.Interest.of(.Readable | .Writable | .Edge), .with(flag)
std.sys.PollEvent { token, readable, writable, hangup, error }
fd numbers: `fd.borrow().raw_fd()` for a std.os.Fd (`fd.raw` is `sealed_field_read`); `BorrowedFd.raw_fd()`.

service std.sys.Signals (default Live = signalfd on Linux; NOT shareable):
  open(signals: Vec<std.sys.Signal>) -> std.sys.SignalWatcher     // Signal: Int Term Hup Quit Usr1 Usr2 (no Winch!)
  poll_fd(w) -> Option<std.os.BorrowedFd>                         // register it in the Poller
  try_recv(w) -> Option<Signal>; wait(w, timeout_ns: Option<u64>) -> Option<Signal>; close(move w)
service std.sys.Dns: resolve(host: str) -> Vec<str> fails { std.sys.DnsError }   // libc getaddrinfo, blocking
service std.sys.TlsRoots: system_roots() -> std.sys.RootSource fails { std.sys.IoError }   // RootSource.Pem { bytes: Bytes } | .Der { .. }
service std.sys.Random: bytes(n: u64) -> Vec<u8> fails { std.os.Errno }
std.sys.Clock.now() -> u64 (monotonic ns); std.sys.Clock.wall() -> std.time.Timestamp (for certificate validity)
std.sys.Env.var(str) -> Option<str>; std.os.args() -> Vec<str> needs { std.sys.Env }
```

`std.sys.Signal` has no SIGWINCH: awl's resize fd needs another route (not probed here; another agent's area).

tls / tls.io (v0.0.19):

```text
tls.TrustStore.system() -> TrustStore needs { std.sys.TlsRoots } fails { tls.Error }
tls.TrustStore.from_pem(pem: [u8]) -> TrustStore fails { tls.Error }   // skips unusable certs; .len(), .skipped()
tls.ServerName.parse(host: str) -> ServerName fails { tls.BadServerName }   // DNS name or IP literal
tls.ClientConfig { server_name: ServerName, roots: TrustStore, alpn: Vec<str> = [], sig_schemes: Vec<SigScheme> = [] }
tls.array32(bytes: [u8]) -> [u8; 32]
tls.Error = Cert { fault: CertError, depth: u8 } | Alert { code: u8, at: Phase } | Protocol { rule: Rule, at: Phase }
          | Truncated { at: Phase } | Io { fault: std.sys.IoError }        // `e.show(mut s)` or "$e"
tls.io.Handshake.client_manual(cfg: tls.ClientConfig, move fd: std.os.Fd, seed: [u8; 32], now: std.time.Timestamp) -> Handshake
tls.io.Handshake.client(cfg, move fd, seed, now, now_ms: u64, timeout_ms: u64) -> Handshake   // with .drive(now_ms)
Handshake.advance(move hs) -> tls.io.Drive needs { std.sys.Net } fails { tls.Error }   // Drive.Waiting { hs } | Drive.Open { stream }; closes the fd on failure
Handshake.wants_write() -> bool; Handshake.borrow_fd() -> BorrowedFd; Handshake.close(move hs)
tls.io.Stream.read(move s, mut plain: std.bytes.Bytes) -> (Stream, tls.io.Flow)     // at most one record per call
tls.io.Stream.write(move s, plain: [u8]) -> (Stream, Flow); Stream.flush(mut s) -> tls.io.Flush (Done | Pending | Failed { error })
tls.io.Flow = Moved { n: u64 } | Blocked | Ended | Failed { error: tls.Error }
Stream.wants_write(), .borrow_fd(), .buffered_read() -> u64, .close(move s) (no close_notify), .shutdown_write(move s) -> Shutdown, .alpn()
```

The socket handed to `tls.io` must be non-blocking (the one from `connect_start` is).

## 4. The working core: a one-thread HTTP/1.1 client over TCP and TLS (`/tmp/claude-0/s/888852506525/scratchpad/probes/blood-net/net2/main.blood`)

Run as `net2bin HOST PORT TLS(0|1) CA(-|system|FILE) IDLE_MS CANCEL_AFTER_N_EVENTS TURNS`. This exact file was built with
`blood build -o net2bin` and produced every result in section 5. `blood check` is clean; `blood lint` only gives
`silent_try_discard` advice for the `let _ = try ...` prints. It is probe code: a port should split it into
dns/tls/http files, add the remaining headers (location, retry-after-ms, content-type html), trailers, and the
stale-kept-connection retry.

```blood
namespace net2

const TOK_SOCK: u64 = 0
const TOK_STDIN: u64 = 1
const TOK_SIG: u64 = 2

@derive(Eq, Show, Copy)
pub enum Wake { Sock, Key, Cancel, Timeout }

@derive(Show)
pub enum NetError {
    Resolve { host: str }
    Connect { detail: str }
    Tls { detail: str }
    Closed
    Cancel
    Timeout
    Http { detail: str }
    Io { detail: str }
}

priv fn io_err(e: std.sys.IoError) -> NetError {
    let d: str = ""
    e.show(mut d)
    NetError.Io { detail: d }
}

@repr(C) @derive(Copy)
struct IntOpt { value: i32 }

/// setsockopt on a raw descriptor: TCP_QUICKACK is not in std.sys.Net.
extern service SockOpt {
    fn setsockopt(fd: i32, level: i32, name: i32, value: IntOpt, len: u32) -> i32 = "setsockopt";
}

/// Ask the kernel to ACK at once (Linux resets the flag after use, so before every wait for a reply).
priv fn quick_ack(fd: i32) needs { SockOpt } {
    let _ = SockOpt.setsockopt(fd, 6, 12, IntOpt { value: 1 }, 4)
}

/// One poll over the socket (readable or writable), stdin and the signal fd. Single thread.
priv fn wait(mut p: std.sys.Poller, mut ev: Vec<std.sys.PollEvent>, sock: i32, want_write: bool, timeout_ms: u64) -> Wake needs { std.sys.Poll, std.sys.Clock } fails { NetError } {
    let interest = if want_write { std.sys.Interest.of(.Writable) } else { std.sys.Interest.of(.Readable) }
    try { std.sys.Poll.modify(mut p, sock, std.sys.Token { raw: TOK_SOCK }, interest)? } catch { e => fail io_err(e) }
    let deadline = std.sys.Clock.now() + timeout_ms * 1_000_000
    loop {
        let now = std.sys.Clock.now()
        if now >= deadline { return Wake.Timeout }
        let n = try { std.sys.Poll.wait(mut p, mut ev, .Some(deadline - now))? } catch { e => fail io_err(e) }
        if n == 0 { continue }
        let key = false
        let sock_ready = false
        for e in ev {
            if e.token.raw == TOK_SIG { return Wake.Cancel }
            if e.token.raw == TOK_STDIN { key = true }
            if e.token.raw == TOK_SOCK { sock_ready = true }
        }
        if key { return Wake.Key }
        if sock_ready { return Wake.Sock }
    }
}

pub fn seed32() -> [u8; 32] needs { std.sys.Random } fails { NetError } {
    let v = try { std.sys.Random.bytes(32)? } catch { _ => fail NetError.Io { detail: "random" } }
    tls.array32(v)
}

priv fn tls_detail(e: tls.Error) -> str {
    let d: str = ""
    e.show(mut d)
    d
}

/// The transport: plain socket or TLS stream over it. Linear (owns the fd).
pub enum Conn {
    Plain { fd: std.os.Fd }
    Tls { s: tls.io.Stream }
}

pub fn Conn.raw(c: Conn) -> i32 {
    match c {
        Conn.Plain { fd } => fd.borrow().raw_fd()
        Conn.Tls { s } => s.borrow_fd().raw_fd()
    }
}

pub fn Conn.close(move c: Conn) needs { std.sys.Net } {
    match move c {
        Conn.Plain { fd } => std.sys.Net.close_quiet(move fd)
        Conn.Tls { s } => s.close()
    }
}

/// Non-blocking dial bounded by `timeout_ms`, interruptible by Ctrl-C; then the TLS handshake when `roots` is given.
pub fn dial(addr: std.sys.SocketAddr, host: str, move roots: Option<tls.TrustStore>, mut p: std.sys.Poller, mut ev: Vec<std.sys.PollEvent>, timeout_ms: u64) -> Conn
    needs { std.sys.Net, std.sys.Poll, std.sys.Clock, std.sys.Random } fails { NetError } {
    let started = try { std.sys.Net.connect_start(addr)? } catch { e => fail NetError.Connect { detail: "${e.kind}" } }
    let fd: std.os.Fd = match move started {
        std.os.TcpConnectStart.Connected { fd } => {
            try { std.sys.Poll.register(mut p, fd.borrow().raw_fd(), std.sys.Token { raw: TOK_SOCK }, std.sys.Interest.of(.Readable))? } catch { e => { std.sys.Net.close_quiet(move fd); fail io_err(e) } }
            fd
        }
        std.os.TcpConnectStart.InProgress { fd } => {
            try { std.sys.Poll.register(mut p, fd.borrow().raw_fd(), std.sys.Token { raw: TOK_SOCK }, std.sys.Interest.of(.Writable))? } catch { e => { std.sys.Net.close_quiet(move fd); fail io_err(e) } }
            let w = try { wait(mut p, mut ev, fd.borrow().raw_fd(), true, timeout_ms)? } catch { e => { std.sys.Net.close_quiet(move fd); fail e } }
            if w is Wake.Cancel { std.sys.Net.close_quiet(move fd); fail NetError.Cancel }
            if w is Wake.Timeout { std.sys.Net.close_quiet(move fd); fail NetError.Connect { detail: "timed out" } }
            try { std.sys.Net.connect_finish(fd)? } catch { e => { std.sys.Net.close_quiet(move fd); fail NetError.Connect { detail: "${e.kind}" } } }
            fd
        }
    }
    let .Some(store) = move roots else { return Conn.Plain { fd } }
    let name = try { tls.ServerName.parse(host)? } catch { tls.BadServerName {} => { std.sys.Net.close_quiet(move fd); fail NetError.Tls { detail: "bad server name" } } }
    let cfg = tls.ClientConfig { server_name: name, roots: store, alpn: ["http/1.1"] }
    let seed = try { seed32()? } catch { e => { std.sys.Net.close_quiet(move fd); fail e } }
    let raw = fd.borrow().raw_fd()
    loop (hs: tls.io.Handshake = tls.io.Handshake.client_manual(cfg, move fd, seed, std.sys.Clock.wall())) {
        // advance() closes the socket itself when it fails
        let d = try { hs.advance()? } catch { e => fail NetError.Tls { detail: tls_detail(e) } }
        match move d {
            tls.io.Drive.Open { stream } => break Conn.Tls { s: stream }
            tls.io.Drive.Waiting { hs: waiting } => {
                let w = try { wait(mut p, mut ev, raw, waiting.wants_write(), timeout_ms)? } catch { e => { waiting.close(); fail e } }
                if w is Wake.Cancel { waiting.close(); fail NetError.Cancel }
                if w is Wake.Timeout { waiting.close(); fail NetError.Timeout }
                continue(waiting)
            }
        }
    }
}

/// Write all of `data`, waiting for writability as needed.
pub fn send_all(move c: Conn, data: [u8], mut p: std.sys.Poller, mut ev: Vec<std.sys.PollEvent>) -> Conn needs { std.sys.Net, std.sys.Poll, std.sys.Clock } fails { NetError } {
    match move c {
        Conn.Plain { fd } => {
            let tx = std.bytes.Bytes.new()
            tx.push_bytes(data)
            let at: u64 = 0
            while at < tx.len() {
                let n = try { std.sys.Net.send_from(fd, tx, at)? } catch {
                    e => if e.kind is std.sys.IoKind.WouldBlock { 0 } else { std.sys.Net.close_quiet(move fd); fail NetError.Closed }
                }
                at += n
                if n == 0 {
                    let w = try { wait(mut p, mut ev, fd.borrow().raw_fd(), true, 30_000)? } catch { e => { std.sys.Net.close_quiet(move fd); fail e } }
                    if !(w is Wake.Sock) { std.sys.Net.close_quiet(move fd); fail NetError.Cancel }
                }
            }
            Conn.Plain { fd }
        }
        Conn.Tls { s } => {
            // 16 KiB of plaintext per record; Blocked: wait for the socket to drain, then go on
            loop (cur: tls.io.Stream = s, at: u64 = 0) {
                if at >= data.len() && !cur.wants_write() { break Conn.Tls { s: cur } }
                let end = if data.len() - at > 16384 { at + 16384 } else { data.len() }
                let (next, flow) = if at < data.len() { cur.write(data[at..end]) } else { (cur, tls.io.Flow.Blocked) }
                match move flow {
                    tls.io.Flow.Moved { n } => continue(next, at + n)
                    tls.io.Flow.Blocked => {
                        let w = try { wait(mut p, mut ev, next.borrow_fd().raw_fd(), true, 30_000)? } catch { e => { next.close(); fail e } }
                        if !(w is Wake.Sock) { next.close(); fail NetError.Cancel }
                        let _ = next.flush()
                        continue(next, at)
                    }
                    tls.io.Flow.Ended => { next.close(); fail NetError.Closed }
                    tls.io.Flow.Failed { error } => { next.close(); fail NetError.Tls { detail: tls_detail(error) } }
                }
            }
        }
    }
}

@derive(Eq, Show, Copy)
pub enum Got { Data, WouldBlock, Eof }

/// One non-blocking read: appends decrypted (or plain) bytes to `into`.
pub fn recv_some(move c: Conn, mut into: std.bytes.Bytes) -> (Conn, Got) needs { std.sys.Net } fails { NetError } {
    match move c {
        Conn.Plain { fd } => {
            let r = try { Result<u64, std.sys.IoKind>.Ok(std.sys.Net.recv_upto(fd, mut into, 16384)?) } catch { e => Result<u64, std.sys.IoKind>.Err(e.kind) }
            match r {
                .Ok(n) => (Conn.Plain { fd }, if n == 0 { Got.Eof } else { Got.Data })
                .Err(kind) => if kind is std.sys.IoKind.WouldBlock { (Conn.Plain { fd }, Got.WouldBlock) } else { std.sys.Net.close_quiet(move fd); fail NetError.Closed }
            }
        }
        Conn.Tls { s } => {
            let (next, flow) = s.read(mut into)
            match move flow {
                tls.io.Flow.Moved { .. } => (Conn.Tls { s: next }, Got.Data)
                tls.io.Flow.Blocked => (Conn.Tls { s: next }, Got.WouldBlock)
                tls.io.Flow.Ended => (Conn.Tls { s: next }, Got.Eof)
                // TCP EOF with no close_notify: HTTP frames its own body, so this is an end of stream too
                tls.io.Flow.Failed { error } => if error is tls.Error.Truncated { .. } { (Conn.Tls { s: next }, Got.Eof) } else { next.close(); fail NetError.Tls { detail: tls_detail(error) } }
            }
        }
    }
}

/// HTTP/1.1 response state over a byte buffer the caller fills: head, then body de-chunked.
pub struct Resp {
    pub rx: std.bytes.Bytes        // raw bytes from the wire not yet consumed
    pub status: u16 = 0
    pub head_done: bool = false
    pub chunked: bool = false
    pub left: Option<u64> = .None  // Content-Length left, or bytes left in this chunk
    pub crlf: bool = false         // a chunk's trailing CRLF is unread
    pub done: bool = false
    pub close: bool = false
    pub retry_after: str = ""
    pub body: std.bytes.Bytes      // decoded body bytes not yet taken as lines
}

pub fn Resp.new() -> Resp { Resp { rx: std.bytes.Bytes.new(), body: std.bytes.Bytes.new() } }

priv fn lower_eq(a: [u8], b: str) -> bool {
    if a.len() != b.len() { return false }
    for i in 0..a.len() {
        let c: u8 = if a[i] >= 'A' && a[i] <= 'Z' { a[i] + 32 } else { a[i] }
        if c != b.byte(i) { return false }
    }
    true
}

priv fn trim(d: [u8]) -> [u8] {
    let a: u64 = 0
    let b: u64 = d.len()
    while a < b && (d[a] == ' ' || d[a] == '\t') { a += 1 }
    while b > a && (d[b - 1] == ' ' || d[b - 1] == '\t' || d[b - 1] == '\r') { b -= 1 }
    d[a..b]
}

/// A raw CRLF line from rx starting at `at`: (start, end-without-CR, next) or None when incomplete.
priv fn raw_line(d: [u8], at: u64) -> Option<(u64, u64)> {
    let nl = d.find_byte(at, d.len(), '\n')
    if nl == d.len() { return .None }
    let end = if nl > at && d[nl - 1] == '\r' { nl - 1 } else { nl }
    .Some((end, nl + 1))
}

/// Parse what rx holds. Returns false when more bytes are needed before any progress.
pub fn Resp.pump(mut r: Resp) -> bool fails { NetError } {
    let progressed = false
    let at: u64 = 0
    if !r.head_done {
        // need the whole head: find CRLFCRLF
        let d: [u8] = r.rx
        let end = d.find(0, d.len(), "\r\n\r\n")
        if end == d.len() {
            if d.len() > 65536 { fail NetError.Http { detail: "response head too large" } }
            return false
        }
        let .Some((e0, n0)) = raw_line(d, 0) else { return false }
        if e0 < 12 || !d[0..7].eq("HTTP/1.") { fail NetError.Http { detail: "not an HTTP response" } }
        let st = std.text.from_utf8_lossy(d[9..12])
        r.status = (std.num.parse_u64(st) ?? 0).to_u16()
        if r.status == 0 { fail NetError.Http { detail: "bad status line" } }
        r.close = d[7] == '0'
        at = n0
        while at < end + 2 {
            let .Some((e, n)) = raw_line(d, at) else { break }
            let line = d[at..e]
            at = n
            let c = line.find_byte(0, line.len(), ':')
            if c == line.len() { continue }
            let name = line[0..c]
            let val = trim(line[c + 1..])
            if lower_eq(name, "transfer-encoding") && std.text.from_utf8_lossy(val).contains("chunked") { r.chunked = true }
            if lower_eq(name, "content-length") { r.left = (try std.num.parse_u64(std.text.from_utf8_lossy(val))).ok() }
            if lower_eq(name, "connection") { r.close = std.text.from_utf8_lossy(val).contains("close") }
            if lower_eq(name, "retry-after") { r.retry_after = std.text.from_utf8_lossy(val) }
        }
        at = end + 4
        if r.chunked { r.left = .Some(0) }
        r.head_done = true
        progressed = true
    }
    loop {
        if r.done { break }
        let d: [u8] = r.rx
        if r.chunked && (r.left ?? 0) == 0 {
            let p0 = at
            if r.crlf {
                let .Some((_, n)) = raw_line(d, p0) else { break }
                p0 = n
            }
            let .Some((e, n)) = raw_line(d, p0) else { break }
            let hex_end = d.find_byte(p0, e, ';')
            let size = try { std.num.parse_u64_radix(std.text.from_utf8_lossy(trim(d[p0..hex_end])), 16)? } catch { _ => fail NetError.Http { detail: "bad chunk size" } }
            if size == 0 {
                // trailer section ends with an empty line
                let .Some((e2, n2)) = raw_line(d, n) else { break }
                if e2 != n { fail NetError.Http { detail: "trailers unsupported in probe" } }
                at = n2
                r.done = true
                progressed = true
                break
            }
            at = n
            r.crlf = true
            r.left = .Some(size)
            progressed = true
        }
        if !r.chunked && r.left is .Some(l) && l == 0 { r.done = true; break }
        let have = d.len() - at
        if have == 0 { break }
        let take = match r.left { .Some(l) => if have < l { have } else { l }, .None => have }
        r.body.push_bytes(d[at..at + take])
        at += take
        progressed = true
        if r.left is .Some(l) {
            r.left = .Some(l - take)
            if !r.chunked && l == take { r.done = true }
        }
    }
    r.rx.consume(at)
    progressed
}

/// Next body line (without LF / CRLF), or None when no complete line is buffered yet.
pub fn Resp.line(mut r: Resp, mut out: std.bytes.Bytes) -> bool {
    let d: [u8] = r.body
    let nl = d.find_byte(0, d.len(), '\n')
    if nl == d.len() {
        if !r.done || d.len() == 0 { return false }
        out.clear()
        out.push_bytes(d)
        r.body.clear()
        return true
    }
    let end = if nl > 0 && d[nl - 1] == '\r' { nl - 1 } else { nl }
    out.clear()
    out.push_bytes(d[0..end])
    r.body.consume(nl + 1)
    true
}

priv fn request_head(method: str, path: str, host: str, key: str, body_len: u64, keep: bool) -> std.bytes.Bytes {
    let b = std.bytes.Bytes.new()
    b.push_str("$method $path HTTP/1.1\r\nHost: $host\r\nUser-Agent: awl\r\nAccept: text/event-stream\r\nContent-Type: application/json\r\nContent-Length: $body_len\r\nConnection: ${if keep { "keep-alive" } else { "close" }}\r\n")
    if key.len() > 0 { b.push_str("Authorization: Bearer $key\r\n") }
    b.push_str("\r\n")
    b
}

/// One streamed POST on `conn`; prints each SSE data line with its arrival time. Returns the connection when reusable.
priv fn exchange(move conn: Conn, host: str, path: str, body: str, idle_ms: u64, cancel_after: u64, mut p: std.sys.Poller, mut ev: Vec<std.sys.PollEvent>) -> Option<Conn>
    needs { std.sys.Net, std.sys.Poll, std.sys.Clock, std.sys.Stdio, std.sys.Env, SockOpt } fails { NetError } {
    let t0 = std.sys.Clock.now()
    let big: str = ""
    if std.sys.Env.var("BIG") is .Some(mb) {
        big.push("{\"messages\":[{\"role\":\"user\",\"content\":\"")
        for _ in 0..(std.num.parse_u64(mb) ?? 1) * 1024 * 16 { big.push("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef") }
        big.push("\"}],\"stream\":true}")
    }
    let payload: view str = if big.len() > 0 { big } else { body }
    let head = request_head("POST", path, host, "sk-test", payload.len(), true)
    head.push_str(payload)
    let quick = std.sys.Env.var("NOQUICK") is .None
    if quick { quick_ack(conn.raw()) }
    let c1 = send_all(move conn, head, mut p, mut ev)?
    let r = Resp.new()
    let line = std.bytes.Bytes.new()
    let keys = std.bytes.Bytes.new()
    let events: u64 = 0
    loop (c: Conn = c1) {
        // drain everything already readable before polling again (TLS may hold several records)
        let (c2, got) = recv_some(move c, mut r.rx)?
        let eof = got is Got.Eof
        try { let _ = r.pump()? } catch { e => { c2.close(); fail e } }
        while r.line(mut line) {
            let ms = (std.sys.Clock.now() - t0) / 1_000_000
            let text = std.text.from_utf8_lossy(line)
            if !r.head_done || r.status != 200 || !text.starts_with("data:") { continue }
            events += 1
            let _ = try std.sys.Stdio.write_out("[$ms ms] $text\n")
            if cancel_after > 0 && events == cancel_after {
                let _ = try std.sys.Stdio.write_out("-- cancelling mid-stream: closing the socket\n")
                c2.close()
                return .None
            }
        }
        if r.done {
            let _ = try std.sys.Stdio.write_out("status ${r.status} done chunked=${r.chunked} reusable=${!r.close}\n")
            if r.close { c2.close(); return .None }
            return .Some(c2)
        }
        if eof {
            let _ = try std.sys.Stdio.write_out("status ${r.status} eof (close-delimited or cut) body_left=${r.body.len()}\n")
            c2.close()
            return .None
        }
        if got is Got.Data { continue(c2) }
        if quick { quick_ack(c2.raw()) }
        let w = try { wait(mut p, mut ev, c2.raw(), false, idle_ms)? } catch { e => { c2.close(); fail e } }
        match w {
            Wake.Sock => continue(c2)
            Wake.Key => {
                keys.clear()
                let n = try { std.sys.Stdio.read_in(mut keys)? } catch { _ => 0 }
                let _ = try std.sys.Stdio.write_out("-- stdin ready during the request: ${n} bytes: ${std.text.from_utf8_lossy(keys).trim()}\n")
                if n == 0 { let _ = try std.sys.Poll.deregister(mut p, 0) }
                continue(c2)
            }
            Wake.Cancel => { c2.close(); fail NetError.Cancel }
            Wake.Timeout => { c2.close(); fail NetError.Timeout }
        }
    }
}

priv fn run(args: Vec<str>) needs { SockOpt, std.sys.Env, std.sys.Net, std.sys.Poll, std.sys.Clock, std.sys.Random, std.sys.Stdio, std.sys.Dns, std.sys.Fs, std.sys.Signals, std.sys.TlsRoots } fails { NetError } {
    // args: host port tls(0|1) ca(-|system|FILE) idle_ms cancel_after turns
    let host = args.get_cloned(0) ?? "127.0.0.1"
    let port = (std.num.parse_u64(args.get_cloned(1) ?? "18081") ?? 80).to_u16()
    let use_tls = (args.get_cloned(2) ?? "0") == "1"
    let ca = args.get_cloned(3) ?? "system"
    let idle_ms = std.num.parse_u64(args.get_cloned(4) ?? "5000") ?? 5000
    let cancel_after = std.num.parse_u64(args.get_cloned(5) ?? "0") ?? 0
    let turns = std.num.parse_u64(args.get_cloned(6) ?? "1") ?? 1
    let t0 = std.sys.Clock.now()
    let ips: Vec<str> = if std.sys.Env.var("DIAL") is .Some(ip) { [ip] } else { try { std.sys.Dns.resolve(host)? } catch { e => fail NetError.Resolve { host: "$e" } } }
    let _ = try std.sys.Stdio.write_out("resolved $host -> ${std.text.join(ips, ",")} in ${(std.sys.Clock.now() - t0) / 1_000_000} ms\n")
    let addr: Option<std.sys.SocketAddr> = .None
    for ip in ips { if addr is .None && !ip.contains(":") { addr = (try std.sys.SocketAddr.parse_ip(ip, port)).ok() } }
    let .Some(a) = addr else { fail NetError.Resolve { host: host.clone() } }

    let p = try { std.sys.Poll.open()? } catch { e => fail io_err(e) }
    defer { let _ = try std.sys.Poll.close(mut p) }
    let ev: Vec<std.sys.PollEvent> = Vec.with_capacity(8)
    let sig = try { std.sys.Signals.open([.Int])? } catch { e => fail io_err(e) }
    defer { let _ = try std.sys.Signals.close(move sig) }
    if std.sys.Signals.poll_fd(sig) is .Some(sfd) {
        try { std.sys.Poll.register(mut p, sfd.raw_fd(), std.sys.Token { raw: TOK_SIG }, std.sys.Interest.of(.Readable))? } catch { e => fail io_err(e) }
    }
    // stdin: registered when it is pollable (a tty, a pipe); a regular file is not (EPERM)
    let _ = try std.sys.Poll.register(mut p, 0, std.sys.Token { raw: TOK_STDIN }, std.sys.Interest.of(.Readable))

    let kept: Option<Conn> = .None
    for turn in 0..turns {
        let t1 = std.sys.Clock.now()
        let conn: Conn = match move kept {
            .Some(c) => c
            .None => {
                let roots: Option<tls.TrustStore> = if !use_tls { .None } else if ca == "system" {
                    .Some(try { tls.TrustStore.system()? } catch { e => fail NetError.Tls { detail: "no CA bundle: ${tls_detail(e)}" } })
                } else {
                    let pem = std.bytes.Bytes.new()
                    try { std.sys.Fs.read_into(ca, mut pem)? } catch { e => fail NetError.Tls { detail: "the CA bundle could not be read: ${e.kind}" } }
                    let store = try { tls.TrustStore.from_pem(pem)? } catch { e => fail NetError.Tls { detail: "bad CA bundle: ${tls_detail(e)}" } }
                    if store.len() == 0 { fail NetError.Tls { detail: "no CA bundle found (0 usable certificates, ${store.skipped()} skipped)" } }
                    .Some(store)
                }
                let c = dial(a, host, move roots, mut p, mut ev, 15_000)?
                let _ = try std.sys.Stdio.write_out("connected${if use_tls { " + TLS handshake" } else { "" }} in ${(std.sys.Clock.now() - t1) / 1_000_000} ms\n")
                c
            }
        }
        let raw = conn.raw()
        kept = exchange(move conn, if port == 80 || port == 443 { host.clone() } else { "$host:$port" }, "/v1/chat/completions", r#"{"messages":[{"role":"user","content":"hi"}],"stream":true}"#, idle_ms, cancel_after, mut p, mut ev)?
        if kept is .None { let _ = try std.sys.Poll.deregister(mut p, raw) }
        let _ = try std.sys.Stdio.write_out("turn $turn took ${(std.sys.Clock.now() - t1) / 1_000_000} ms\n")
    }
    if move kept is .Some(c) { c.close() }
}

pub fn main() -> u8 needs { std.sys.Net, std.sys.Poll, std.sys.Clock, std.sys.Random, std.sys.Stdio, std.sys.Dns, std.sys.Fs, std.sys.Signals, std.sys.TlsRoots, std.sys.Env } {
    provide { SockOpt } {
        try { run(std.os.args())?; 0 } catch {
            NetError.Cancel => { std.sys.Stdio.eprintln("cancelled (SIGINT)"); 130 }
            e => { std.sys.Stdio.eprintln("error: $e"); 1 }
        }
    }
}
```

Notes on the code above, learned from the compiler:

- A `Conn` holding a `std.os.Fd` or `tls.io.Stream` is linear: every path must consume it (`close`, return, or move into
  the next loop state). The pattern that works is `fn f(move c: Conn, ..) -> Conn` and stateful loops
  `loop (c: Conn = c1) { ... continue(c2) }`. `match move c { ... }` to take the payload.
- An error handler that must close first: `try { op()? } catch { e => { c2.close(); fail e } }`.
- A `catch` with one error type can bind it (`e => ...`, `"$e"` works with `Show`). An enum error cannot be matched
  with `Type { .. }` (`unsupported_pattern: ... is an enum and cannot be matched with a struct pattern`): name
  variants, or bind `e`. `X { .. } as e` does not exist. `_ =>` must come last, and an arm for a failure the body
  cannot raise is `unreachable_catch_arm`.
- `try expr` gives a `Result`; `(try expr).ok()` an `Option`; `match (try x) { .. }` needs the parentheses
  (`match try x {` is a syntax error). A leading-dot `.Ok(..)` inside `try { }` has no expected type: write
  `Result<u64, std.sys.IoKind>.Ok(..)`.
- Extern C: `extern service SockOpt { fn setsockopt(...) -> i32 = "setsockopt"; }`; `main` wires it with
  `provide { SockOpt } { .. }` and must NOT list it in its own `needs` (else `service_wiring: cannot provide ... package
  does not declare capability .Unsafe`); helpers list `needs { SockOpt }`. A `@repr(C) @derive(Copy) struct` parameter
  passes as a pointer.
- Layer parameters: `pub layer CaFile(path: str): std.sys.TlsRoots needs { std.sys.Fs } { fn system_roots() ... }`
  (`view path: str` is a syntax error).
- stdin: `Poll.register(mut p, 0, ..)` works for a tty/pipe; after EOF (read returns 0) deregister it or the poll spins.
  A regular file or `/dev/null` as stdin: the register may fail (epoll EPERM) so the probe ignores that error.

## 5. Results (all with the binary of section 4 unless noted)

| Check | Result |
|---|---|
| TCP connect by IP | ok, 0-4 ms |
| TCP connect by name | `std.sys.Dns.resolve("localhost")` -> `["127.0.0.1"]` (libc getaddrinfo; strace shows the nscd socket probe); unknown name -> `DnsError.NotFound { host: no-such-host.invalid }` |
| Own resolver (/etc/hosts + UDP A query, poll 2 s) | ok, `net4` (section 6): CNAME+A reply parsed, 2 s timeout per dead server, falls to the next nameserver |
| Refused connect | `IoError` kind text `Connection refused` |
| Plain HTTP, chunked SSE paced 300 ms/event | events printed at 1, 301, 603, 903 ... ms: **incremental**, not after the body ends |
| `--mode length --split 2`, `--mode close --split 2`, chunked `--split 3` | all read correctly (close mode ends at EOF) |
| Keep-alive: second request on the same socket | ok (`reusable=true`), server log `_conn` stays 1 |
| 21 keep-alive turns, plain / TLS, **without** TCP_QUICKACK | 43-44 ms per turn (869 / 919 ms total): the delayed-ACK stall awl's e2e forbids |
| same **with** `setsockopt(fd, IPPROTO_TCP=6, TCP_QUICKACK=12, 1)` before each wait | 0 ms per turn (1 ms / 4 ms total) |
| Idle timeout (100 ms against the paced stream) | `NetError.Timeout` after the first event |
| Cancel mid-stream after 3 events (close the socket) | returns at 601 ms; nothing else read |
| SIGINT while a request is in flight (`pkill -INT`) | poll wakes on the signalfd, exit path "cancelled (SIGINT)", status 130; no default-action kill |
| stdin data while streaming (pipe) | reported between events ("stdin ready during the request: 6 bytes: hello"), stream continues |
| 8 MB request body, plain and TLS | server logged all 8,388,732 bytes (TLS: 16 KiB records, `Flow.Blocked` -> wait writable -> `flush`) |
| Threads | `strace -f`: zero `clone`; one `epoll_create1` |
| TLS 1.3 to python `ssl` (fake_sse.py), CA + leaf (ECDSA P-256), custom CA file | handshake 1-10 ms, stream ok |
| TLS to `openssl s_server -tls1_3`: ECDSA leaf, RSA-2048 chain, `-ciphersuites TLS_CHACHA20_POLY1305_SHA256` | handshake ok |
| TLS to `openssl s_server -tls1_2` | fails: `Error.Alert { code: 70, at: Phase.ServerHello }` (protocol_version). The Zig reference awl also fails against the same server (`TlsAlert`) |
| TLS to `s_server -tls1_3 -groups P-384` | fails: `Error.Alert { code: 40, at: Phase.ServerHello }` (client offers X25519 and P-256 only) |
| e2e.sh's own certificate (`openssl req -x509`, which sets `CA:TRUE`), `AWL_CA_FILE=c.pem` | **fails**: `Error.Cert { fault: CertError.CaAsLeaf, depth: 0 }`. Reference awl accepts it |
| self-signed with `-addext basicConstraints=CA:FALSE`, used as its own anchor | ok in Blood **and** in the reference awl |
| server cert not in the system bundle | `Error.Cert { fault: CertError.UnknownIssuer, depth: 0 }`; system bundle (115 certs) loads + fails in 6 ms total |
| name mismatch (cert SAN `DNS:localhost`, dial `127.0.0.1`) | `Error.Cert { fault: CertError.NameMismatch, depth: 0 }`; IP SANs work (`IP:127.0.0.1`) |
| missing CA file | `Fs.read_into` fails, kind text `No such file or directory` |
| SNI / verification name | `tls.ServerName.parse(host)`; CN is never used, SAN only |
| System CA store | `tls.TrustStore.system()` via `std.sys.TlsRoots.Live`: first readable of `/etc/ssl/certs/ca-certificates.crt`, `/etc/pki/tls/certs/ca-bundle.crt`, `/etc/ssl/ca-bundle.pem`, `/etc/pki/tls/cacert.pem`, `/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem`, `/etc/ssl/cert.pem`, `/usr/local/share/certs/ca-root-nss.crt`. `SSL_CERT_FILE` is deliberately not read |
| A real-world chain | through a local CONNECT tunnel to this sandbox's egress proxy (which re-terminates TLS), host `github.com`, system bundle: handshake ok in 227 ms, HTTP 403 read. A direct connection to a real API server was not possible here (UNVERIFIED against OpenAI/OpenRouter/Google endpoints themselves) |

TLS facts from pkg/tls README: TLS 1.3 only; suites AES-128-GCM, AES-256-GCM, ChaCha20-Poly1305; groups X25519, P-256;
server signatures Ed25519, ECDSA P-256/P-384, RSA-PSS; no resumption, 0-RTT, client certificates, OCSP. "Pre-alpha and
unaudited, not for production" is stated in every README. All big hosted APIs speak TLS 1.3; an old self-hosted
gateway that only speaks 1.2 cannot be reached.

## 6. Own resolver, as dns.zig (`/tmp/claude-0/s/888852506525/scratchpad/probes/blood-net/net4/main.blood`, built and run; its test passes)

`net4bin NAME [RESOLV_CONF]`; for the probe a nameserver line may carry `ip:port`. Output:
`localhost -> 127.0.0.1 (0 ms)`, `api.example.com -> 10.1.2.3 (0 ms)` (fake server: CNAME then A),
`slow.example.com -> not found (2002 ms)`, dead server first then live: `10.1.2.3 (2002 ms)`.

```blood
namespace net4

/// "a.b.c.d" as bytes, else None.
pub fn parse_ip(s: str) -> Option<[u8; 4]> {
    let ip = try std.sys.Ipv4Addr.parse(s)
    match (ip) { .Ok(a) => .Some(a.octets()), .Err(_) => .None }
}

pub fn from_hosts(text: str, name: str) -> Option<[u8; 4]> {
    for l0 in text.lines() {
        let l: str = match (try l0.find("#")) { .Ok(i) => l0[0..i].clone(), .Err(_) => l0.clone() }
        let ip: Option<[u8; 4]> = .None
        let first = true
        for w in l.replace("\t", " ").split(" ") {
            if w.is_empty() { continue }
            if first {
                first = false
                ip = parse_ip(w)
                if ip is .None { break }
                continue
            }
            if std.text.eq_ignore_ascii_case(w, name) { return ip }
        }
    }
    .None
}

/// A standard recursive A query for `name`.
pub fn build_query(id: [u8; 2], name: str) -> Option<std.bytes.Bytes> {
    let pkt = std.bytes.Bytes.new()
    pkt.push_bytes([id[0], id[1], 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0])
    for l in name.split(".") {
        if l.is_empty() { continue }
        if l.len() > 63 || pkt.len() + 1 + l.len() + 5 > 512 { return .None }
        pkt.push_byte(l.len().to_u8())
        pkt.push_str(l)
    }
    pkt.push_bytes([0, 0, 1, 0, 1])
    .Some(pkt)
}

priv fn skip_name(r: [u8], start: u64) -> Option<u64> {
    let i = start
    while i < r.len() {
        let c = r[i]
        if c == 0 { return .Some(i + 1) }
        if c & 0xc0 == 0xc0 { return if i + 2 <= r.len() { .Some(i + 2) } else { .None } }
        i += 1 + c.to_u64()
    }
    .None
}

priv fn be16(r: [u8], at: u64) -> u64 { (r[at].to_u64() << 8) | r[at + 1].to_u64() }

/// The first A record in a reply to the query `id`.
pub fn parse_answer(r: [u8], id: [u8; 2]) -> Option<[u8; 4]> {
    if r.len() < 12 || r[0] != id[0] || r[1] != id[1] || (r[3] & 0x0f) != 0 { return .None }
    let qd = be16(r, 4)
    let an = be16(r, 6)
    let i: u64 = 12
    for _ in 0..qd { i = skip_name(r, i)? + 4 }
    for _ in 0..an {
        i = skip_name(r, i)?
        if i + 10 > r.len() { return .None }
        let typ = be16(r, i)
        let len = be16(r, i + 8)
        i += 10
        if i + len > r.len() { return .None }
        if typ == 1 && len == 4 { return .Some([r[i], r[i + 1], r[i + 2], r[i + 3]]) }
        i += len
    }
    .None
}

/// One A query over UDP to `ns`, 2 s.
pub fn query(ns: std.sys.SocketAddr, name: str) -> Option<[u8; 4]> needs { std.sys.Net, std.sys.Poll, std.sys.Random } {
    let rnd = std.sys.Random.bytes(2) ?? [0, 0]
    let id: [u8; 2] = [rnd[0], rnd[1]]
    let pkt = build_query(id, name)?
    let fd = (try std.sys.Net.socket(.V4, .Datagram)).ok()?
    defer std.sys.Net.close_quiet(move fd)
    if (try std.sys.Net.send_to(fd, ns, pkt)).is_err() { return .None }
    let p = (try std.sys.Poll.open()).ok()?
    defer { let _ = try std.sys.Poll.close(mut p) }
    if (try std.sys.Poll.register_fd(mut p, fd.borrow(), std.sys.Token { raw: 0 }, std.sys.Interest.of(.Readable))).is_err() { return .None }
    let ev: Vec<std.sys.PollEvent> = []
    let n = (try std.sys.Poll.wait(mut p, mut ev, .Some(2_000_000_000))).ok()?
    if n == 0 { return .None }
    let rb = std.bytes.Bytes.new()
    let info = (try std.sys.Net.recv_from(fd, mut rb, 1024)).ok()?
    let _ = info
    parse_answer(rb, id)
}

pub fn resolve(name: str, resolv: str) -> Option<[u8; 4]> needs { std.sys.Net, std.sys.Poll, std.sys.Random, std.sys.Fs } {
    if name.is_empty() || name.len() > 253 { return .None }
    if (try std.sys.Fs.read_text("/etc/hosts")).ok() is .Some(hosts) {
        if from_hosts(hosts, name) is .Some(ip) { return .Some(ip) }
    }
    let conf = (try std.sys.Fs.read_text(resolv)).ok()?
    let tried: u64 = 0
    for line in conf.lines() {
        if !line.starts_with("nameserver") { continue }
        let rest = line[10..].trim()
        // "ip" or, for this probe only, "ip:port"
        let addr = if rest.contains(":") { try std.sys.SocketAddr.parse(rest) } else { try std.sys.SocketAddr.parse_ip(rest, 53) }
        let .Ok(ns) = addr else { continue }
        tried += 1
        if query(ns, name) is .Some(ip) { return .Some(ip) }
        if tried == 3 { break }
    }
    .None
}

pub fn main() needs { std.sys.Net, std.sys.Poll, std.sys.Random, std.sys.Fs, std.sys.Stdio, std.sys.Env, std.sys.Clock } {
    let args = std.os.args()
    let name = args.get_cloned(0) ?? "localhost"
    let t0 = std.sys.Clock.now()
    let r = resolve(name, args.get_cloned(1) ?? "/etc/resolv.conf")
    let ms = (std.sys.Clock.now() - t0) / 1_000_000
    match r {
        .Some(ip) => std.sys.Stdio.eprintln("$name -> ${ip[0]}.${ip[1]}.${ip[2]}.${ip[3]} ($ms ms)")
        .None => std.sys.Stdio.eprintln("$name -> not found ($ms ms)")
    }
}

test "dns: query layout and hosts parsing" {
    let q = build_query([0xab, 0xcd], "api.example.com") ?? std.bytes.Bytes.new()
    assert q.len() == 12 + 1 + 3 + 1 + 7 + 1 + 3 + 1 + 4
    assert q.view_of()[0..16].eq([0xab, 0xcd, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 3, 'a', 'p', 'i'])
    assert from_hosts("# c\n127.0.0.1 localhost Awl-Host # x\n::1 ip6\n", "awl-host") is .Some(_)
    assert from_hosts("127.0.0.1 localhost\n", "other") is .None
    assert parse_ip("1.2.3") is .None
}
```

Choice for the port: `std.sys.Dns.resolve` (2 lines, libc getaddrinfo, honours nsswitch, blocking and not cancellable)
or the code above (same behaviour as awl today, no libc resolver, each query bounded by 2 s).

## 7. std.json, base64, hex, sha256 (`/tmp/claude-0/s/888852506525/scratchpad/probes/blood-net/net3`, `blood test`: 9 passed)

Types for an SSE chunk; unknown keys are ignored by default, `default: true` fills a missing key, `rename` handles
the keyword `function`:

```blood
namespace net3

@derive(std.Json)
pub struct FnDelta {
    @std.Json(default: true) name: Option<str>
    @std.Json(default: true) arguments: Option<str>
}

@derive(std.Json)
pub struct ToolDelta {
    @std.Json(default: true) index: u64
    @std.Json(default: true) id: Option<str>
    @std.Json(default: true, rename: "function") func: Option<FnDelta>
}

@derive(std.Json)
pub struct Delta {
    @std.Json(default: true) role: Option<str>
    @std.Json(default: true) content: Option<str>
    @std.Json(default: true) reasoning_content: Option<str>
    @std.Json(default: true) tool_calls: Vec<ToolDelta>
}

@derive(std.Json)
pub struct Choice {
    @std.Json(default: true) delta: Option<Delta>
    @std.Json(default: true) finish_reason: Option<str>
}

@derive(std.Json)
pub struct Usage {
    @std.Json(default: true) prompt_tokens: u64
    @std.Json(default: true) completion_tokens: u64
}

@derive(std.Json)
pub struct ApiError {
    @std.Json(default: true) message: Option<str>
}

@derive(std.Json)
pub struct Chunk {
    @std.Json(default: true) choices: Vec<Choice>
    @std.Json(default: true) usage: Option<Usage>
    @std.Json(default: true) error: Option<ApiError>
}
```

Tests (all pass):

```blood
namespace net3

test "derive: an SSE chunk with unknown fields, null and missing keys, unicode escapes" {
    let src = r#"{"id": "x", "object": "chat.completion.chunk", "model": "", "choices": [{"index": 0, "delta": {"content": "h\u00e9ll \ud83d\ude00 \n\"q\""}, "finish_reason": null, "logprobs": {"a":[1,2,{"b":null}]}}]}"#
    let c: Chunk = std.json.decode<Chunk>(src)?
    assert c.choices.len() == 1
    let .Some(d) = c.choices[0].delta else { fail std.NotFound {} }
    assert (d.content ?? "") == "héll 😀 \n\"q\""
    assert c.choices[0].finish_reason is .None
    assert c.usage is .None
    assert c.error is .None
}

test "derive: tool call deltas, usage, error object" {
    let c: Chunk = std.json.decode<Chunk>(r#"{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_1","type":"function","function":{"name":"read","arguments":"{\"pa"}}]}}],"usage":{"prompt_tokens":101,"completion_tokens":10,"total_tokens":111}}"#)?
    let .Some(d) = c.choices[0].delta else { fail std.NotFound {} }
    assert d.tool_calls[0].index == 1
    let .Some(f) = d.tool_calls[0].func else { fail std.NotFound {} }
    assert (f.arguments ?? "") == "{\"pa"
    assert (c.usage ?? Usage { prompt_tokens: 0, completion_tokens: 0 }).prompt_tokens == 101
    let e: Chunk = std.json.decode<Chunk>(r#"{"error":{"message":"overloaded","code":529}}"#)?
    let .Some(ae) = e.error else { fail std.NotFound {} }
    assert (ae.message ?? "") == "overloaded"
}

test "derive: numbers a server may send for a u64" {
    let a = try std.json.decode<Usage>(r#"{"prompt_tokens":101.0,"completion_tokens":1e2}"#)
    let b = try std.json.decode<Usage>(r#"{"prompt_tokens":-1}"#)
    let c = try std.json.decode<Usage>(r#"{"prompt_tokens":"7"}"#)
    let d = try std.json.decode<Usage>(r#"{"prompt_tokens":18446744073709551616}"#)
    let e = try std.json.decode<Usage>(r#"{"prompt_tokens":null}"#)
    dbg(a.is_ok()); dbg(b.is_ok()); dbg(c.is_ok()); dbg(d.is_ok()); dbg(e.is_ok())
    if a is .Err(x) { dbg(x.format()) }
    if e is .Err(x) { dbg(x.format()) }
    assert true
}

test "cursor: walk without allocating, raw strings, kinds, missing keys" {
    let src = r#"{"a":{"b":[10,20,{"c":"x\ny"}]},"n":-3,"f":1.5,"t":true,"z":null,"s":"\u2713"}"#
    let root = std.json.Cursor.new(src)
    assert root.field("a")?.field("b")?.index(1)?.as_u64()? == 20
    assert root.field("a")?.field("b")?.index(2)?.field("c")?.as_str()? == "x\ny"
    assert root.field("a")?.field("b")?.index(2)?.field("c")?.as_str_raw()?.len() == 4
    assert root.field("n")?.as_i64()? == -3
    assert root.field("f")?.as_f64()? == 1.5
    assert root.field("s")?.as_str()? == "✓"
    assert root.opt_field("nope")? is .None
    assert root.field("z")?.kind()? is .Null
    assert root.opt_str("s")? is .Some(_)
    assert root.field("a")?.raw()?.len() == 26
    // iterate fields and elements
    let keys: str = ""
    let it = root
    while it.next_field()? is .Some(f) { keys.push(f.key_str()?) }
    assert keys == "anftzs"
    let sum: u64 = 0
    let arr = root.field("a")?.field("b")?
    while arr.next_elem()? is .Some(e) { if e.kind()? is .Number { sum += e.as_u64()? } }
    assert sum == 30
}

test "partial and invalid JSON: what the errors look like" {
    let cut = r#"{"path":"src/main.zig","old":"abc"#
    let r = try std.json.Cursor.new(cut).field("path")
    dbg(r.is_ok())
    let r2 = try std.json.Cursor.new(cut).field("old")
    dbg(r2.is_ok())
    let r3 = try std.json.decode<Usage>("{\"prompt_tokens\": 1,}")
    if r3 is .Err(x) { dbg(x.format()) }
    let r4 = try std.json.Doc.parse(cut)
    if r4 is .Err(x) { dbg(x.format_in(cut)) }
    let r5 = try std.json.Doc.parse("{\"a\":1} trailing")
    dbg(r5.is_ok())
    let r6 = try std.json.Cursor.new(r#"{"a":"\ud800"}"#).field("a")?.as_str()
    dbg(r6.is_ok())
    assert true
}

test "framer: values out of a stream cut anywhere" {
    let f = std.json.Framer.new()
    let a = r#"{"a":[1,2,"}"#
    let b = r#""]} {"b":2}"#
    assert f.feed(a) is .NeedMore
    let r = f.feed(b)
    dbg(r)
    assert true
}

test "build: escapes, control bytes, non-ascii, numbers" {
    let out = std.bytes.Bytes.new()
    out.push_str("{\"role\":\"user\",\"content\":")
    std.json.push_str(mut out, "a\"b\\c\nd\te\u{1}f é ✓ 😀 \u{7f} </script>")
    out.push_str(",\"n\":")
    out.push_u64(18446744073709551615)
    out.push_str(",\"i\":")
    out.push_i64(-42)
    out.push_str("}")
    let s = out.to_str()?
    dbg(s)
    // round trip
    let back = std.json.Cursor.new(out).field("content")?.as_str()?
    assert back == "a\"b\\c\nd\te\u{1}f é ✓ 😀 \u{7f} </script>"
    assert std.json.Cursor.new(out).field("n")?.as_u64()? == 18446744073709551615
    // bytes that are not UTF-8 (a tool's output): what push_str_bytes writes
    let raw = std.bytes.Bytes.new()
    let bad: [u8; 4] = [0x61, 0xff, 0xc3, 0x62]
    std.json.push_str_bytes(mut raw, bad)
    dbg(std.enc.hex_str(raw))
    // derive encode
    let u = Usage { prompt_tokens: 1, completion_tokens: 2 }
    assert std.json.encode(u) == r#"{"prompt_tokens":1,"completion_tokens":2}"#
    let fd = FnDelta { name: .Some("x\"y"), arguments: .None }
    let _ = dbg(std.json.encode(fd))
}

test "base64, hex, sha256, hmac" {
    assert std.enc.base64_str("ABC", .Standard) == "QUJD"
    assert std.enc.base64_str("A", .Standard) == "QQ=="
    assert std.enc.base64_str("A", .UrlNoPad) == "QQ"
    let dec = std.enc.base64_decode_vec("aGVsbG8gd29ybGQ=", .Standard)?
    assert std.text.from_utf8(dec)? == "hello world"
    assert (try std.enc.base64_decode_vec("aGVs\nbG8=", .Standard)).is_err()
    let s: str = "data:image/png;base64,"
    std.enc.push_base64(mut s, "hi!", 3, .Standard)
    assert s == "data:image/png;base64,aGkh"
    assert std.enc.hex_str(std.crypto.sha256("abc")) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let h = std.crypto.Sha256.new()
    h.update("a")
    h.update("bc")
    assert std.enc.hex_32(h.finish()) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    assert std.enc.hex_decode_vec("00ff10")?.len() == 3
    assert std.enc.hex_str(std.crypto.hmac_sha256("key", "The quick brown fox jumps over the lazy dog")) == "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8"
}

test "tolerant numbers through the cursor" {
    let c = std.json.Cursor.new(r#"{"prompt_tokens":101.0,"b":1e2,"c":null,"d":12345678901234567890}"#)
    assert c.field("prompt_tokens")?.as_f64()?.to_u64() == 101
    assert c.field("b")?.as_f64()?.to_u64() == 100
    assert c.opt_u64("c")? is .None
    assert c.u64_or("c", 7)? == 7
    assert c.field("d")?.as_u64()? == 12345678901234567890
    assert (try c.field("prompt_tokens")?.as_u64()).is_err()
    // the number's own text, for a hand-written reader
    assert std.text.from_utf8_slice(c.field("b")?.raw()?)? == "1e2"
}
```

What they show:

- `std.json.decode<T>(str)` / `decode_bytes<T>([u8])`: unknown fields skipped; `\u00e9`, surrogate pairs
  (`\ud83d\ude00`) and simple escapes decoded; a lone surrogate decodes (replaced by U+FFFD by default).
- **A `u64` field refuses `101.0`, `1e2`, `-1`, `"7"`, 2^64 and `null`** (`field \`prompt_tokens\`: expected u64, found
  Token.Number at byte 17`; `... found Token.Null`). `default: true` covers a missing key only, not `null`. awl's
  `jint.zig` accepts floats for counts: in the port declare such fields `Option<f64>` (UNVERIFIED as a derive field;
  `Cursor.as_f64()?.to_u64()` is verified) or read usage with a `Cursor` (`opt_u64`, `u64_or(key, fallback)` treat
  `null` as absent; `as_f64` reads `101.0` and `1e2`; `raw()` gives the number's text).
- `std.json.Cursor.new(bytes)`: allocation-free walking: `.field(k)?`, `.opt_field(k)?`, `.index(i)?`, `.next_field()?`
  (`Field { key_raw, value }`, `.key_str()?`, `.key_eq(s)`), `.next_elem()?`, `.kind()?`
  (Null Bool Number Str Array Object), `.as_str()?` (owned, unescaped), `.as_str_raw()?` (bytes between the quotes,
  still escaped), `.raw()?` (the value's source text), `.skip_value()`. It is lazy: on a cut document
  `{"path":"src/main.zig","old":"abc` both `.field("path")` and `.field("old")` succeed; only reading the cut value
  fails. That is the "tolerant partial JSON" tool: complete leading fields of a truncated tool-call argument can be read.
- Errors: `std.json.Bad { at, field, expected, found }`; `.format()` -> `expected str, found Token.Close at byte 20`;
  `.format_in(src)` adds line:column. `Doc.parse` rejects trailing text after a value.
- Streams of values: `std.json.Framer` (`feed(chunk) -> FeedResult`: `NeedMore`, `Value { span, consumed }`,
  `Invalid`, `Eof`) frames complete values out of chunks cut anywhere (not needed for SSE, where a line is a value).
- Building: there is no need for a DOM. `std.json.push_str(mut out: Bytes, s: str)` writes a quoted, escaped string:
  `"a\"b\\c\nd\te\u0001f é ✓ 😀 <DEL raw> </script>"` (control bytes as `\u00XX`/short escapes, non-ASCII raw, DEL raw
  unless `push_str_with(.., PutStrOptions { escape_del: true })`, `/` not escaped). Numbers: `out.push_u64`, `push_i64`
  (u64 max round-trips). `std.json.encode(x)` for derived types writes `null` for `None`
  (`{"name":"x\"y","arguments":null}`; `@std.Json(omit_empty: true)` exists to drop it, UNVERIFIED here).
- **`push_str_bytes` does not validate UTF-8**: bytes `61 ff c3 62` come out as `"a\xff\xc3b"` raw (hex `2261ffc36222`),
  which is invalid JSON. Tool output that may hold non-UTF-8 bytes must go through `std.text.from_utf8_lossy(bytes)` first.
- base64: `std.enc.base64_str(bytes, .Standard) -> str` (`.StandardNoPad`, `.Url`, `.UrlNoPad`);
  `std.enc.push_base64(mut s: str, bytes, len, .Standard)` appends (the data-URL case);
  `std.enc.base64_decode_vec(s, .Standard) -> Vec<u8> fails { std.Malformed }` is strict: an embedded newline fails
  (PEM bodies need the whitespace removed first; `tls.TrustStore.from_pem` does its own).
- hex: `std.enc.hex_str([u8]) -> str`, `hex_32([u8; 32])`, `hex_decode_vec(str)`. sha256: `std.crypto.sha256(data) -> [u8; 32]`,
  incremental `std.crypto.Sha256.new()/.update()/.finish()`. `std.crypto.hmac_sha256(key, data) -> [u8; 32]`. Test
  vectors ("abc", the HMAC "quick brown fox" vector) pass.
- `dbg(x)` returns `x`: as the last statement of a test it is a type error (`expected (), found str`); write `let _ = dbg(x)`.

## 8. pkg/http: what works and where it stops

`/tmp/claude-0/s/888852506525/scratchpad/probes/blood-net/net1/main.blood` (streaming POST with headers, custom CA layer), built and run:

```blood
namespace net1

priv fn show_err(e: http.ClientError) -> str {
    match e {
        http.ClientError.Request { method: _, url, kind } => "request error url=$url kind=$kind"
        http.ClientError.Response { status, kind, .. } => "response error status=$status kind=$kind"
    }
}

priv fn run(url: str) needs { http.Tls, std.sys.Net, std.sys.Poll, std.sys.Clock, http.HostLookup, std.sys.Stdio } fails { http.ClientError, http.InvalidHeader, std.sys.IoError } {
    let req = http.ClientRequest.post(url)
        .with_json_body(r#"{"messages":[{"role":"user","content":"hi"}],"stream":true}"#)
        .with_header("Accept", "text/event-stream")?
        .with_bearer("sk-test")?
        .with_timeout(http.ClientTimeout { connect_ms: 15000, headers_ms: 0, total_ms: 0, idle_ms: 5000 })
    let t0 = std.sys.Clock.now()
    let s = http.HttpStream.open(req, http.StreamConfig { allow_http: true, allow_private_ips: true })?
    defer http.HttpStream.close(move s)
    std.sys.Stdio.write_out("status ${s.status()} framing ${s.framing()} ct=${s.header("content-type") ?? "-"} at ${(std.sys.Clock.now() - t0) / 1000000}ms\n")?
    while s.next_chunk()? is .Some(chunk) {
        let ms = (std.sys.Clock.now() - t0) / 1000000
        std.sys.Stdio.write_out("[$ms ms] ${chunk.len()} bytes: ${std.text.from_utf8_lossy(chunk).trim()}\n")?
    }
    std.sys.Stdio.write_out("done=${s.is_done()} read=${s.bytes_read()}\n")?
}

/// AWL_CA_FILE: the trust store is this one PEM file instead of the system bundle.
pub layer CaFile(path: str): std.sys.TlsRoots needs { std.sys.Fs } {
    fn system_roots() -> std.sys.RootSource fails { std.sys.IoError } {
        let pem = std.bytes.Bytes.new()
        std.sys.Fs.read_into(path, mut pem)?
        std.sys.RootSource.Pem { bytes: pem }
    }
}

pub fn main() -> u8 needs { std.sys.Env } {
    let args = std.os.args()
    let url = args.get_cloned(0) ?? "http://127.0.0.1:18081/v1/chat/completions"
    if args.get_cloned(1) is .Some(ca) {
        return provide { std.sys.Host, http.DnsLookup } { provide { CaFile(ca) } { provide { http.tls.Live } { go(url) } } }
    }
    provide { std.sys.Host, http.DnsLookup, http.tls.Live } { go(url) }
}

priv fn go(url: str) -> u8 needs { http.Tls, std.sys.Net, std.sys.Poll, std.sys.Clock, http.HostLookup, std.sys.Stdio } {
    {
        try { run(url)?; 0 } catch {
            http.ClientError.Request { url, kind, .. } => { std.sys.Stdio.eprintln("request error url=$url kind=$kind"); 1 }
            http.ClientError.Response { status, kind, .. } => { std.sys.Stdio.eprintln("response error status=$status kind=$kind"); 1 }
            std.sys.IoError { .. } => { std.sys.Stdio.eprintln("io"); 1 }
            http.InvalidHeader.EmptyName | http.InvalidHeader.EmptyBearerToken => { std.sys.Stdio.eprintln("bad header"); 1 }
            http.InvalidHeader.BadNameByte { .. } | http.InvalidHeader.BadValueByte { .. } => { std.sys.Stdio.eprintln("bad header byte"); 1 }
        }
    }
}
```

- Plain HTTP needs `StreamConfig { allow_http: true, allow_private_ips: true }` (defaults refuse `http://` with
  `RequestError.Insecure` and loopback/private addresses).
- Output against the paced server: `status 200 framing BodyFraming.Chunked ct=text/event-stream at 1ms`, then one
  decoded chunk per event at 1, 301, 602, ... ms: `next_chunk()` returns bytes as they arrive. `next_sse(mut parser)`,
  `for_each_sse`, `http.stream_request_sse(req, config, on_event)` exist too (SseEvent { event, data, id, retry }); UNVERIFIED.
- The request it sends (captured with nc): `POST /v1/chat/completions HTTP/1.1`, `Host: 127.0.0.1:18700`,
  `User-Agent: blood`, **`Connection: close`**, `Accept: text/event-stream`, `Authorization: Bearer sk-test`,
  `Content-Type: application/json`, `Content-Length: 59`. A new connection per `HttpStream.open`; no reuse.
- HTTPS with the system store: `provide { std.sys.Host, http.DnsLookup, http.tls.Live }`. Custom CA file: put a
  `std.sys.TlsRoots` layer in a nested `provide` (in the same `provide` as `std.sys.Host` it is `ambiguous_provider`,
  with or without `std.sys.TlsRoots = CaFile(ca)`): `provide { std.sys.Host, http.DnsLookup } { provide { CaFile(ca) } {
  provide { http.tls.Live } { go(url) } } }`. Verified: CA+leaf stream ok; wrong CA ->
  `RequestError.Tls { kind: TlsErrorKind.UnknownCa, detail: Error.Cert { fault: CertError.UnknownIssuer, depth: 0 } }`;
  e2e-style cert -> `TlsErrorKind.BadCert, detail: Error.Cert { fault: CertError.CaAsLeaf, depth: 0 }`; unreadable CA
  path -> `TlsErrorKind.UnknownCa, detail: failed to load system trust roots: Error.Io { fault: <path>: <reason> }`.
  `http.tls.Live` calls `TlsRoots.system_roots()` on **every** connect. Handshake through it took 58 ms on loopback
  (1-10 ms with the hand-rolled client).
- One thread: `strace -f` of the HTTPS run shows no `clone`.

`/tmp/claude-0/s/888852506525/scratchpad/probes/blood-net/net5/main.blood` (timeouts, ClientFetch, cancellation with tasks), built and run:

```blood
namespace net5

priv fn req(url: str, t: http.ClientTimeout) -> http.ClientRequest {
    http.ClientRequest.post(url).with_json_body(r#"{"messages":[],"stream":true}"#).with_timeout(t)
}

priv fn cfg() -> http.StreamConfig { http.StreamConfig { allow_http: true, allow_private_ips: true } }

priv fn say(s: str) needs { std.sys.Stdio } { std.sys.Stdio.eprintln(s) }

priv fn describe(e: http.ClientError) -> str {
    match e {
        http.ClientError.Request { url, kind, .. } => "Request url=$url kind=$kind"
        http.ClientError.Response { status, kind, .. } => "Response status=$status kind=$kind"
    }
}

/// Idle timeout while streaming, connect timeout, refused, DNS failure: the errors pkg/http reports.
priv fn timeouts() needs { http.Tls, std.sys.Net, std.sys.Poll, std.sys.Clock, http.HostLookup, std.sys.Stdio } {
    let cases: Vec<(str, str)> = [
        ("idle 100ms on a paced stream", "http://127.0.0.1:18081/v1/chat/completions"),
        ("connect 300ms to a black hole", "http://10.255.255.1:81/x"),
        ("refused", "http://127.0.0.1:1/x"),
        ("dns failure", "http://no-such-host.invalid/x"),
        ("https to a plain-http port", "https://127.0.0.1:18081/x"),
    ]
    for c in cases {
        let t0 = std.sys.Clock.now()
        let r = try { one(c.1)? }
        let ms = (std.sys.Clock.now() - t0) / 1_000_000
        match r {
            .Ok(n) => say("${c.0}: ok, $n chunks ($ms ms)")
            .Err(e) => say("${c.0}: ${describe(e)} ($ms ms)")
        }
    }
}

priv fn one(url: str) -> u64 needs { http.Tls, std.sys.Net, std.sys.Poll, std.sys.Clock, http.HostLookup } fails { http.ClientError } {
    let s = http.HttpStream.open(req(url, http.ClientTimeout { connect_ms: 300, headers_ms: 2000, total_ms: 0, idle_ms: 100 }), cfg())?
    defer http.HttpStream.close(move s)
    let n: u64 = 0
    while s.next_chunk()? is .Some(_) { n += 1 }
    n
}

/// Whole-body calls through ClientFetch: GET with headers, a 404, POST.
priv fn fetches() needs { http.Client, std.sys.Stdio } {
    let r = try { http.Client.execute(http.ClientRequest.get("http://127.0.0.1:18083/v1/models"))? }
    match r {
        .Ok(resp) => say("GET /v1/models: ${resp.status} ${std.text.from_utf8_lossy(resp.body)}")
        .Err(e) => say("GET /v1/models: ${describe(e)}")
    }
}

/// The task alternative: one task reads the stream, another cancels it after 700 ms (standing in for a key press).
priv fn tasks_cancel() needs { http.Tls, std.sys.Net, std.sys.Poll, std.sys.Clock, http.HostLookup, std.sys.Stdio, std.tasks.Tasks } {
    let src = std.tasks.CancelSource.new()
    let t0 = std.sys.Clock.now()
    scope {
        let watcher = fork { cancel_later(src.share()) }
        let r = try { read_with_cancel(src.token())? }
        let ms = (std.sys.Clock.now() - t0) / 1_000_000
        match r {
            .Ok(n) => say("tasks: stream ended by itself after $n chunks ($ms ms)")
            .Err(e) => say("tasks: ${describe(e)} ($ms ms)")
        }
        std.tasks.Task.join_ok(move watcher)
    }
    std.tasks.CancelSource.close(move src)
}

priv fn cancel_later(move s: std.tasks.CancelSource) needs { std.tasks.Tasks, std.sys.Clock } {
    let _ = try std.tasks.sleep(std.time.millis(700))
    s.cancel()
    std.tasks.CancelSource.close(move s)
}

priv fn read_with_cancel(tok: std.tasks.CancelToken) -> u64 needs { http.Tls, std.sys.Net, std.sys.Poll, std.sys.Clock, http.HostLookup, std.sys.Stdio, std.tasks.Tasks } fails { http.ClientError } {
    let s = http.HttpStream.open_with_cancel(req("http://127.0.0.1:18081/v1/chat/completions", http.ClientTimeout.streaming()), cfg(), tok)?
    defer http.HttpStream.close(move s)
    let n: u64 = 0
    while s.next_chunk_with_cancel(tok)? is .Some(_) {
        n += 1
        say("tasks: chunk $n")
    }
    n
}

pub fn main() needs { std.sys.Env } {
    let mode = std.os.args().get_cloned(0) ?? "timeouts"
    if mode == "timeouts" { provide { std.sys.Host, http.DnsLookup, http.tls.Live } { timeouts() } }
    if mode == "fetch" { provide { std.sys.Host, http.DnsLookup, http.ClientFetch(http.ClientFetchConfig { allow_http: true, allow_private_ips: true }) } { fetches() } }
    if mode == "tasks" { provide { std.sys.Host, http.DnsLookup, http.tls.Live, std.tasks.PoolTasks } { tasks_cancel() } }
}
```

Output:

```text
idle 100ms on a paced stream: Request url=http://127.0.0.1:18081/v1/chat/completions kind=RequestError.Timeout { phase: TimeoutPhase.Idle } (101 ms)
connect 300ms to a black hole: ... kind=RequestError.Connect { detail: Connection refused } (0 ms)     <- this sandbox refuses instead of dropping; a real connect timeout is UNVERIFIED
refused: Request url=http://127.0.0.1:1/x kind=RequestError.Connect { detail: Connection refused } (0 ms)
dns failure: Request url=http://no-such-host.invalid/x kind=RequestError.Dns { host: no-such-host.invalid, detail: no address found } (1 ms)
https to a plain-http port: ... kind=RequestError.Timeout { phase: TimeoutPhase.Connect } (300 ms)   <- connect_ms covers DNS + dial + TLS handshake
GET /v1/models: 200 {"data": [{"id": "fake-model"}]}                                              <- ClientFetch, whole body
tasks: chunk 1 / chunk 2 / chunk 3
tasks: Request url=http://127.0.0.1:18081/v1/chat/completions kind=RequestError.Cancelled (702 ms)
```

- `ClientTimeout { connect_ms: 10_000, headers_ms: 30_000, total_ms: 60_000, idle_ms: 30_000 }`, 0 disables a phase;
  `ClientTimeout.streaming()` exists. An idle timeout is a failure of the stream, not a "nothing yet, call again":
  `HttpStream` cannot be used as a non-blocking source inside awl's own poll loop.
- Cancellation needs tasks: `provide { ..., std.tasks.PoolTasks }`, `std.tasks.CancelSource.new()`, `.token()`,
  `.share()` into a `fork { }`, `HttpStream.open_with_cancel(req, cfg, tok)`, `next_chunk_with_cancel(tok)`; cancelling
  fails the read with `RequestError.Cancelled` within ~2 ms (plain TCP; TLS waits poll in 50 ms slices per the source
  comment, UNVERIFIED). `strace`: 2 `clone3` (pool threads). `std.tasks.sleep(std.time.millis(700))` takes a
  `std.time.Duration` and fails `std.tasks.Cancelled`.
- ClientFetch: `provide { std.sys.Host, http.DnsLookup, http.ClientFetch(http.ClientFetchConfig { allow_http: true,
  allow_private_ips: true }) }`, `http.Client.execute(req)? -> ClientResponse { status, body, .. }`; buffers the body, one
  connection per request. Fine for awl's small GETs (`/models`, quota), not needed if the hand-rolled client exists.
- pkg/http has no proxy/CONNECT support, no content decompression (awl uses neither), and README-documented retry and
  redirect helpers (`execute_with_retry`, `RetryConfig`, `Retry-After`) for the buffered client only (UNVERIFIED).

## 9. One thread or tasks? (question 4)

- **One thread works and matches awl's design**: section 4's `wait()` is awl's `http.waitFor`: one `Poll.wait` over the
  socket, stdin/tty (fd 0), and the signal fd, with a deadline; add more fds (a pty, a child's pipe, an eventfd) with
  more tokens. A tick hook for redraws is a shorter `timeout_ns` slice and a callback between waits, as in the Zig code.
  The TLS layer never blocks: `tls.io` returns `Flow.Blocked` / `Drive.Waiting` and the caller polls. DNS through
  `std.sys.Dns` is the only blocking step (use section 6's resolver to bound it).
- **Tasks alternative** (verified, section 8): the request runs with a `CancelToken`; another task waits for input and
  cancels. Costs: OS threads (awl is single-threaded by design), `std.sys.Signals` is not `shareable` and its docs ask
  to open watchers before worker threads start, `race`/`scope` join all arms before continuing, and all UI state shared
  with the reader must go through `std.sync` types. Not recommended for the port; nothing in awl needs it.

## 10. Blockers and gaps

1. **e2e.sh certificate refused** (`CertError.CaAsLeaf`): pkg/tls rejects a server certificate whose basicConstraints
   says CA:TRUE, which `openssl req -x509` produces by default. No switch exists in `tls.ClientConfig`
   (fields: server_name, roots, alpn, sig_schemes). Fix on the test side: add `-addext basicConstraints=CA:FALSE` to the
   `openssl req` line in the fork's tests/e2e.sh (verified: Blood accepts it, and so does the Zig reference binary), or
   generate CA + leaf. Tried: custom roots = that cert via `TrustStore.from_pem` (hand-rolled) and via a `TlsRoots`
   layer (pkg/http): both `CaAsLeaf`.
2. **Error texts differ**: e2e greps `TlsCertificateNotVerified` for an untrusted server; Blood gives
   `Error.Cert { fault: CertError.UnknownIssuer, depth: 0 }`. The port must map `tls.Error.Cert` to awl's wording
   (e.g. print `TlsCertificateNotVerified` for `Cert { .. }`) or the test must change. The missing-bundle messages are
   the port's own strings (the probe prints "the CA bundle could not be read: ...").
3. **TLS 1.3 only, groups X25519/P-256 only**: a TLS-1.2-only server gives `Alert { code: 70 }`; a P-384-only server
   `Alert { code: 40 }`. No workaround inside Blood. (The reference awl also failed against `openssl s_server -tls1_2`
   here, so this may not be a regression; hosted APIs all offer 1.3.) pkg/tls is declared unaudited pre-alpha.
4. **No TCP_QUICKACK in std.sys.Net** -> 43 ms per keep-alive turn, failing awl's "< 400 ms for 21 turns" checks.
   Works with one FFI symbol (`ffi: Ffi { symbols: ["setsockopt"] }` + `extern service`, section 4): 0 ms per turn.
   If the port must be FFI-free this stays a blocker (alternatives not found: `std.os.set_option(fd: std.os.Fd, level,
   name, value) needs { std.os.Libc }` exists but also counts as FFI (`ffi: Ffi {}`) and needs the owning `Fd`, which a
   `tls.io.Stream` does not lend; UNVERIFIED).
5. **pkg/http `HttpStream` cannot be awl's client**: always `Connection: close`; no way to wait on other fds; cancel
   only through tasks/threads; CA bundle reloaded per connect. Use section 4 instead. (`http.Client.Reactor` has pooling
   and streaming per the README; not probed, and it is built around its own poller and task pool.)
6. **`std.sys.Signals` has no SIGWINCH** (Int, Term, Hup, Quit, Usr1, Usr2 only): awl's resize wake-up needs another
   mechanism (outside this probe).
7. **`std.json` derive is strict about integers** (no `101.0`, no `null` for `u64`): use `Cursor` or float-typed fields
   for token counts (section 7).
8. **Binaries link libc dynamically** (`ldd` shows libc.so.6); awl is static and libc-free. Not a networking question;
   noted because `std.sys.Dns` is libc `getaddrinfo`.
9. Not verified here: a connect that really times out (the sandbox answers "refused" for unroutable addresses), a
   direct handshake with a real API host (no direct egress), IPv6, the stale-kept-connection retry (the pieces exist:
   `Poll.wait(.., .Some(0))`, `Net.readable(fd)`), `Net.shutdown_write` before close.
