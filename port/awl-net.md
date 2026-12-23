# awl-net: porting specification for dns, tls, http, llm, auth, agy, quota, mcp

Source of truth: `/home/user/awl/src/{dns,tls,http,llm,auth,agy,quota,mcp}.zig` (5,657 Zig lines, tests
included). Every file was read whole. Line numbers below are Zig source lines.

Conventions in this document:
- "byte-for-byte" marks text a shell/python suite greps, or that goes to the model/terminal.
- Blood notes are marked VERIFIED (compiled and run by me under
  `/tmp/claude-0/s/888852506525/scratchpad/probes/awl-net/`) or UNVERIFIED (read in Blood's source or docs
  only). Almost all Blood notes are UNVERIFIED: this task was a reading task.

Contents: 0. Shared facts, 1. dns, 2. tls, 3. http, 4. llm, 5. auth, 6. agy, 7. quota, 8. mcp,
9. Porting sequence, 10. Cross-module interfaces, 11. Hardest 10 pieces, 12. Blood notes and probes.

---

## 0. Shared facts for all eight modules

### 0.1 Sizes

| file | lines | of which tests (approx.) | `test` blocks |
|---|---|---|---|
| dns.zig | 138 | 28 | 1 |
| tls.zig | 186 | 5 | 1 |
| http.zig | 453 | 90 | 3 |
| llm.zig | 1571 | ~640 | 16 |
| auth.zig | 221 | 53 | 3 |
| agy.zig | 509 | 225 | 10 |
| quota.zig | 936 | 38 | 3 |
| mcp.zig | 1643 | 420 | 16 |

### 0.2 Helper modules these files lean on (owned by other clusters)

`buf.zig` `Buf` (used by all but dns/auth): one mmap-reserved virtual region, never reallocates.
- `Buf.init(cap)` (comptime-callable; cap rounded up to a page; no memory until first use).
- `items() []u8`, `extend(n) []u8` (grows by n, **silently truncated at capacity**, returns the new tail),
  `add(s)`, `byte(c)`, `print(fmt, args)`, `free()`, `full()` (`len == cap`), `reset()`, `truncate(n)`.
- Fields `base: ?[*]u8`, `len`, `cap` are read and written directly by llm (`b.len = ...`), quota (`Scratch`)
  and mcp (`region`, `scratch`, `s.rb.len -= ...`).
- `bufm.escape(out, s)`: JSON string escaping with UTF-8 repair (invalid byte -> U+FFFD); `\" \\ \n \r \t`,
  other controls and 0x7f as `\u00xx` lowercase hex. `bufm.str(out, s)`: the same inside quotes.
- The "silent truncation at capacity" is load-bearing: callers test `full()` afterwards (llm `stream`
  non-200 body, mcp `readLine` -> `TooBig`, mcp `request` -> `TooBig`).

`jint.zig`: `Int(T)` (a JSON integer that accepts `12`, `"12"`, `12.0`, `12.00`; refuses `12.5`, negatives
for unsigned, overflow) and `Str` (a JSON string only; refuses arrays/numbers). Both are `struct { v }` with a
custom `jsonParse`. Used by llm (Chunk, models) and agy (Result).

`sys.zig` symbols used across the cluster: `fd_t = i32`, `Error = error{Sys, Interrupted, NotFound, Exists,
Access, Timeout}`, `check(rc)`, `read`, `writeAll` (both retry EINTR), `close`, `open(path, flags, mode)`,
`readFile(path, buf)` (whole small file into a caller buffer; a file larger than the buffer is silently cut),
`exists`, `getenv` (scans `sys.envp`, which tests replace), `envp`, `z(buf, s)` (NUL-terminate), `nowNs()`
(monotonic), `wallSec()`, `quickAck(fd)` (TCP_QUICKACK before each read), `configPath(buf, sub)`
(`$XDG_CONFIG_HOME` if absolute, else `~/.config`), `homeConfig`, `childEnvp(src, buf)`, `unblockAll()`,
`setupSignals()`, `sigfd` (signalfd for SIGINT, -1 if none), `drainSignals()`, `tick` (optional UI hook),
`tick_ms`, `maybeTick()`, `key_fd`, `keyTick()`, `eventPoll()`, `runEvent()`, `settleDue()`,
`settleMs(ms)`, `winch_fd`, `drainResize()`, `stdout`, `stderr`.

Other modules: `sandbox` (`enforce`, `no_net`, `paths_only`, `resolve(abs, out)`, `writable(abs)`,
`exposed(p)`, `plainFile(p)`, `lockedHere(p)`, `hideSecret(i, p)`, `showConfig(dir)`, `lockSettings()`,
`setup(root)`), `session` (`dirPath(buf) ?[]const u8`, `mkdirs(p)`, `stamp(ms, *[24]u8)`), `redact`
(`on`, `marker = "[REDACTED]"`, `scan(b).len`, `edge(s)`), `ui` (`quiet`, `reasoning(s)`, `content(s)`,
`forming(name, bytes)`, `note(fmt, args)`), `fit.addRow(b, s, w)`, `agents.unquote(s, out)`,
`agents.beat()`, `agent.fmtTokens(n, b)`, `agent.projectRoot(cwd)`, `image` (`vision`, `no_vision`,
`attach(bytes, name)`), `build_options.version`.

### 0.3 Import graph and its cycles

```
dns   -> sys
tls   -> sys, http (wait, idle_ms), buf
http  -> sys, dns, tls, buf
llm   -> jint, http, sys, tls (epoch only), ui, buf, redact, fit, agents (unquote, beat)
auth  -> sys, http (Url type; parseUrl in tests)
agy   -> sys, sandbox, buf, jint
quota -> sys, http, sandbox, auth, agy, session (stamp), buf, mcp (J, get, str),
         agent (fmtTokens, projectRoot), tls (detail)
mcp   -> sys, http (waitFor), sandbox, buf, redact, session (dirPath, mkdirs), ui (note),
         image (vision, no_vision, attach), build_options (version)
```

Cycles, and which direction is essential:
- **http <-> tls.** Essential: http -> tls (connect/writeAll/flush/read/pending). tls -> http is only
  `http.wait(fd, http.idle_ms)` inside the socket read callback. Break it by moving `wait`, `waitFor`,
  `idle_ms` and `connect_ms` into a lower module (call it `netwait`) that both import.
- **llm -> agents -> agent -> llm.** Essential: agent -> llm. llm uses only `agents.unquote` (a JSON string
  unescaper into a fixed buffer) and `agents.beat()` (a heartbeat). Move `unquote` to a JSON utility; pass
  `beat` as a hook or put it in the low module.
- **quota -> agent / mcp, tools -> quota.** Essential: tools/tui/main -> quota. `agent.fmtTokens` and
  `agent.projectRoot` are leaf utilities; the J reader (`mcp.J`, `mcp.get`, `mcp.str`) belongs in a JSON
  utility module that mcp and quota both import.
- **mcp -> http.waitFor**: again only the shared poll loop.
- **mcp -> ui/image/session**: one direction, no cycle (those do not import mcp).

### 0.4 State model

All eight files keep their state in file-level `var`s (single-threaded program; one connection at a time).
Blood refuses a mutable top-level value (VERIFIED, exact message in section 12), so each module's globals
become one state struct owned by the program and passed `mut`, or a stateful service layer. Each section
lists every global so nothing is lost in that move.

### 0.5 Environment variables read directly in these files

`AWL_CA_FILE` (tls), `AWL_KEY`, `AWL_KEY_CMD` (auth, quota), `AWL_AGY`, `AWL_AGY_MODEL`, `AWL_AGY_MODELS`,
`HOME` (agy, mcp), `AWL_ACCOUNTS` (quota), `AWL_MCP`, `PATH`, `XDG_RUNTIME_DIR` (mcp); through sys:
`XDG_CONFIG_HOME`, `HOME`; through session.dirPath: `XDG_STATE_HOME` (tests show
`$XDG_STATE_HOME/awl/sessions`).

Set from main.zig into these modules (not read here): `AWL_TIMEOUT` -> `http.idle_ms`
(`0` -> `-1` = forever; else `min(s, 2_000_000) * 1000`; default 600 s), `AWL_THINK_MAX` ->
`llm.think_max = 4 * N`, `AWL_REPEAT` -> `llm.repeat_on = (value != "off")`, `AWL_MCP_TIMEOUT` ->
`mcp.timeout_ms = max(N, 1) * 1000` (default 60), `AWL_URL` (default `http://127.0.0.1:12434`; `gcp` ->
`quota.vertexUrl()`), `AWL_NETWORK=off` -> `sandbox.no_net`.

---

## 1. dns.zig (138 lines)

### Purpose
Resolve a host name to one IPv4 address without libc: `/etc/hosts` first, then one UDP A query to each
`nameserver` in `/etc/resolv.conf` (at most 3 tried, 2 s each). IPv4 only. No caching, no search domains,
no TCP fallback, no AAAA.

### Globals
None.

### Public API
- `pub fn resolve(name: []const u8) ?[4]u8` : null for empty or > 253 bytes, or when nothing answers.
  Reads both files into one 64 KB stack buffer (a longer file is cut). A resolv.conf line counts when it
  *starts with* `nameserver` (no leading whitespace allowed; `nameserverX` would also match and then fail
  `parseIp`); the remainder is trimmed of ` \t\r`. Non-IPv4 nameservers are skipped and do not count toward
  the 3 tries. An unreadable `/etc/hosts` is ignored; an unreadable resolv.conf returns null.
- `pub fn parseIp(s: []const u8) ?[4]u8` : exactly four `.`-separated decimal u8 parts
  (`std.fmt.parseInt(u8, .., 10)`: accepts a leading `+`, and `_` between digits, refuses empty, > 255).
  Used by http.parseUrl.
- `pub fn buildQuery(pkt: *[512]u8, id: [2]u8, name: []const u8) ?usize` : header
  `id[0] id[1] 01 00 00 01 00 00 00 00 00 00` (RD set, QDCOUNT 1), labels from `name` with trailing dots
  trimmed, then `00 00 01 00 01` (root, type A, class IN). Null when a label is empty or > 63 bytes or the
  packet would pass 512.
- `pub fn parseAnswer(r: []const u8, id: [2]u8) ?[4]u8` : null when shorter than 12, id mismatch, or
  RCODE (`r[3] & 0x0f`) != 0. Skips QDCOUNT questions (`skipName` + 4), then walks ANCOUNT records
  (name, 10 fixed bytes, rdata); returns the first with type 1 and rdlength 4. Bounds-checked everywhere.

### Private helpers
- `fromHosts(text, name)` : per line, cut at `#`, tokenize on ` \t\r`, first token must parse as IPv4
  (so `::1` lines are skipped), any later token equal to `name` ignoring ASCII case wins.
- `query(ns, name)` : `getrandom` 2 bytes for the id, UDP socket (`SOCK_DGRAM|SOCK_CLOEXEC`), `sendto`
  port 53, `poll(POLLIN, 2000 ms)`, `recvfrom` into 1024 bytes, `parseAnswer`. Note: this poll is a bare
  `poll`, not `http.waitFor`: Ctrl-C does not interrupt a lookup, and EINTR fails the try.
- `skipName(r, start)` : stops at a 0 byte (returns i+1) or at a compression pointer (`c & 0xc0 == 0xc0`,
  returns i+2); otherwise advances `1 + c`.

### OS facilities
Files `/etc/hosts`, `/etc/resolv.conf`. Syscalls: getrandom, socket, sendto, poll, recvfrom, close.
Wire: DNS over UDP (RFC 1035), one question, recursion desired.

### Zig techniques
`std.mem.splitScalar`, `tokenizeAny`, `trim`, `trimEnd`, `startsWith`, `indexOfScalar`,
`std.ascii.eqlIgnoreCase`, `std.fmt.parseInt`, `std.mem.readInt(u16, .., .big)`, `nativeToBig`,
`@bitCast([4]u8 -> u32)` for `sockaddr.in.addr`, array literal assignment into slices
(`pkt[0..12].* = .{...}`), fixed stack buffers (64 KB, 512, 1024).

### Tests (1)
"dns: query layout and answer parsing with a compressed name and a CNAME first": query length and first 16
bytes for `api.example.com` with id `ab cd`; a hand-built reply with a compressed CNAME then an A record
gives `10.1.2.3`; wrong id -> null; RCODE 3 -> null; `fromHosts` with comments, mixed case and an IPv6
line; `parseIp("1.2.3")` null.

### Must keep
- The error text is in main.zig (`cannot resolve {s} (checked /etc/hosts and the resolv.conf
  nameservers)`), not here.
- e2e: "host name in AWL_URL resolved through /etc/hosts" (`awl-e2e.test`), so `/etc/hosts` must be read
  directly, case-insensitively.

### Blood notes
`std.sys.Dns.resolve(host: str) -> Vec<str> fails { std.sys.DnsError }` exists (UNVERIFIED; it reads as a
getaddrinfo wrapper: `std.sys.CAddrInfo`, `EAI_*` constants). Using it would change behaviour (IPv6
answers, search domains, nsswitch) and drops the 2 s/3 servers bound. A faithful port keeps awl's own
resolver over `std.sys.Net` UDP: `dial_udp(addr)` / `Net.send_to` / `Net.recv_from` exist (UNVERIFIED);
a 2 s receive timeout needs `std.sys.Poll` or a socket option (UNVERIFIED which is available).
`buildQuery`, `parseAnswer`, `skipName`, `fromHosts`, `parseIp` are pure byte code and port directly.

### Size / risk
~110 lines of Blood. Low risk for the pure parts; medium for the UDP + timeout plumbing.

---

## 2. tls.zig (186 lines)

### Purpose
HTTPS for the model server: Zig's `std.crypto.tls.Client` (TLS 1.2 and 1.3) over awl's own socket, with
certificates checked against a PEM CA bundle (system paths or `AWL_CA_FILE`). Exactly one TLS connection
exists at a time, so the client and all four 16 KB+ buffers are globals. An `epoch` counter lets llm.zig
know its kept connection's TLS state was replaced by a later handshake.

### Globals
| name | role |
|---|---|
| `fd: i32 = -1` | the socket of the current TLS connection |
| `pub epoch: u32 = 0` | `+%= 1` per `connect` (wraps); llm compares it with `kept_epoch` |
| `cancelled`, `timed_out: bool` | set by the read callback; decide which error `read`/`connect` return |
| `sock_in: std.Io.Reader`, `sock_out: std.Io.Writer` | raw-socket reader/writer with custom vtables |
| `in_buf, out_buf, tls_in, tls_out: [Client.min_buffer_len]u8` | socket and TLS record buffers |
| `client: Client` | the one TLS client |
| `bundle: Bundle = .empty`, `bundle_loaded: bool`, `bundle_lock: std.Io.RwLock` | CA store, loaded once per process |
| `pub detail: []const u8 = ""` | why the last `connect` failed; read by main, agent, tools, quota |
| `no_io: std.Io` (const) | dummy Io handed to std; never called on Linux |

### Public API
- `pub const Error = error{ Tls, Closed, Cancel, Timeout }`
- `pub fn connect(s: i32, host: []const u8) Error!void` : sets `fd`, bumps `epoch`, clears flags, loads
  the bundle (failure -> `detail = "no CA bundle found (set AWL_CA_FILE)"` for NoBundle, else
  `"the CA bundle could not be read"`, returns `error.Tls`), `Client.Options.entropy_len` bytes of entropy from `getrandom`,
  then `Client.init` with SNI/verification host = `host`, `realtime_now = sys.wallSec()`,
  `allow_truncation_attacks = true` (HTTP frames the body). On failure: `error.Cancel` if Ctrl-C arrived
  during the handshake, otherwise `detail = @errorName(e)` and `error.Tls`.
- `pub fn writeAll(data: []const u8) Error!void` : into the TLS writer (buffered); failure -> `Closed`.
- `pub fn flush() Error!void` : flush TLS writer then socket writer; failure -> `Closed`.
- `pub fn pending() usize` : decrypted bytes buffered and not yet taken (http `reusable` requires 0).
- `pub fn read(dest: []u8) Error!usize` : at least one byte (blocks for the next record); 0 at end of
  stream; `Cancel` / `Timeout` / `Closed` from the flags.

### Private helpers
- `streamIn` (reader vtable): `sys.quickAck(fd)`, then `http.wait(fd, http.idle_ms)`; Cancel sets
  `cancelled`, a false return sets `timed_out`; then one `sys.read`; 0 -> EndOfStream.
- `drainOut` (writer vtable): `sys.writeAll` of the buffered bytes and each data slice (with splat).
- `loadBundle()` : once. Path = `AWL_CA_FILE` or the first existing of
  `/etc/ssl/certs/ca-certificates.crt`, `/etc/pki/tls/certs/ca-bundle.crt`, `/etc/ssl/ca-bundle.pem`,
  `/etc/ssl/cert.pem`. Reads up to 8 MB. For each `-----BEGIN CERTIFICATE-----` ... `-----END
  CERTIFICATE-----` block: base64-decode ignoring ` \t\r\n`, `bundle.parseCert(.., now)`; a certificate
  that does not parse (or is expired) is dropped without spoiling the rest; a base64 error fails the whole
  load (`Decode`). Zero usable certificates -> `NoBundle`. A set but unreadable `AWL_CA_FILE` is
  `NoBundle` too (no fallback to the system paths).

### OS facilities
getrandom; read/write on the socket; open/read of the bundle file; wall clock for certificate validity.
Wire: TLS 1.2/1.3 client, SNI, X.509 chain validation, no client certificates, no ALPN, no resumption.

### Zig techniques
`std.crypto.tls.Client`, `std.crypto.Certificate.Bundle` (`bytes`, `parseCert`, `map.count()`),
`std.Io.Reader/Writer` vtables with caller-owned buffers, `std.base64.standard.decoderWithIgnore`,
`std.heap.page_allocator`, `@errorName`, wrapping add `+%=`.

### Tests (1)
"tls: the system bundle loads when present": skipped when no bundle; otherwise `loadBundle()` succeeds and
the map is non-empty.

### Must keep (byte-for-byte)
- `detail` strings: `no CA bundle found (set AWL_CA_FILE)`, `the CA bundle could not be read`.
- **`TlsCertificateNotVerified`**: tests/e2e.sh line 62 greps the program's output for this exact word when
  a self-signed server is checked against the system bundle (exit code 2). In Zig it is
  `@errorName` of std's error; a port must produce this literal for "chain does not lead to a trusted
  root". Other Zig error names that users see the same way (not grepped by tests):
  `TlsCertificateHostMismatch`-style names; choose and document a fixed mapping.
- e2e line 57: with `AWL_CA_FILE=/nonexistent` the output must contain `TLS` or `CA` and exit non-zero.
  The surrounding sentence is in main.zig/agent.zig: `TLS to {host} failed: {detail}. AWL_CA_FILE=path
  points at another CA bundle.`
- e2e line 54 and 1195: a self-signed EC P-256 certificate (`openssl req -x509 -newkey ec
  prime256v1`, CN=localhost, SAN DNS:localhost) passed as `AWL_CA_FILE` must be accepted as its own root,
  against Python's `ssl` server, including on a kept-alive connection.
- `epoch` semantics and `pending()`.

### Blood notes (UNVERIFIED unless said)
- `pkg/tls` is a sans-I/O **TLS 1.3 only** client/server with X.509 path validation ("TLS 1.3 only" in its
  README). Zig's client also speaks TLS 1.2. A model server that offers only TLS 1.2 would stop working.
  The e2e test itself says "TLS 1.3".
- `tls.TrustStore.from_pem(pem: [u8]) -> TrustStore fails { Error }`, `TrustStore.system() needs
  { std.sys.TlsRoots }`, `TrustStore.len()`, `TrustStore.skipped()` exist (pkg/tls/trust.blood). Whether
  `from_pem` drops one unparsable certificate and keeps the rest, as awl does, was not checked.
- `pkg/tls/io` has `Handshake.client_manual(move cfg, move fd: std.os.Fd, seed: [u8; 32], now)` and
  `Stream.read / write / flush / buffered_read` over `std.sys.Net`; the "manual" variants look like the
  ones to drive from awl's own poll loop (needed for Ctrl-C and the idle timeout). `Stream.buffered_read`
  is the candidate for `pending()`.
- The caller supplies 32 random bytes and the verification time, matching awl's getrandom + wallSec.
- pkg/tls README: "early pre-alpha and unaudited. Do not use it in production."
- The trust-failure error must be mapped to the literal `TlsCertificateNotVerified`.

### Size / risk
~150 lines of glue if `pkg/tls` + `pkg/tls/io` fit; **high risk**: TLS 1.2 gap, driving a handshake from
awl's poll loop, error-name mapping, behaviour against Python's ssl server.

---

## 3. http.zig (453 lines)

### Purpose
A minimal HTTP/1.1 client over one raw IPv4 socket (plain, or through tls.zig). The request is written
from caller-owned body segments (no request buffer); the response is read through a fixed 16 KB buffer,
de-chunked, and offered as raw body runs or as lines (SSE). It also owns the program's central
"wait on an fd" loop, which every blocking wait in awl goes through.

### Globals
| name | role |
|---|---|
| `base_b: [1024]u8` | storage for a URL base that got `/v1` appended (one URL per run; `Url.base` points into it) |
| `pub var idle_ms: i32 = 600_000` | no byte for this long ends a request; `< 0` waits forever. Temporarily overwritten by llm (250), quota (30_000), agent, tools |
| `pub const connect_ms: i32 = 15_000` | connect timeout |
| `pub var api_head: []const u8 = ""` | extra header lines (each ending CRLF) for one JSON API request; also switches `Accept` to `application/json`. Set and reset by quota.zig around a request |

### Types and public API

```zig
pub const Url = struct {
    ip: [4]u8 = .{ 127, 0, 0, 1 },
    port: u16 = 80,
    host: []const u8 = "127.0.0.1", // as typed, with its port if any
    name: []const u8 = "127.0.0.1", // without the port (Host header, TLS server name)
    base: []const u8 = "/v1",
    tls: bool = false,
    named: bool = false,            // ip comes from resolve(), not the URL
};
pub const Error = error{ BadUrl, Connect, Http, Closed, Cancel, Resolve, Tls } || sys.Error;
```
(so `Error` also has `Sys, Interrupted, NotFound, Exists, Access, Timeout`).

- `pub fn parseUrl(s0: []const u8) Error!Url` rules, in order:
  1. `http://` stripped; `https://` stripped, `tls = true`, `port = 443`; any other `://` -> `BadUrl`;
     no scheme at all is accepted as http.
  2. At the first `/`: path `p` = rest with trailing `/` trimmed. If non-empty: kept as `base` when it ends
     with `/v1`, `/openai` or `/openapi`; otherwise `base = p ++ "/v1"` (formatted into `base_b`;
     > 1024 -> `BadUrl`). Empty path -> default `/v1`.
  3. `host = name =` what precedes the path. At the **last** `:`: `port = parseInt(u16)` (failure ->
     `BadUrl`), `name` = before it.
  4. Empty name -> `BadUrl`. `localhost` -> returned as is (ip 127.0.0.1, `named = false`).
     A dotted quad -> `ip` set. Otherwise every byte must be alphanumeric, `-` or `.` (else `BadUrl`:
     `bad_host` fails) and `named = true`.
  Slices `host`, `name`, `base` alias the input string or `base_b`: the input must outlive the Url.
- `pub fn resolve(u: *Url) Error!void` : no-op unless `named`; `dns.resolve(u.name)` or `error.Resolve`.
- `pub fn wait(fd, timeout_ms: i32) Error!bool` = `waitFor(fd, POLLIN, timeout_ms)`.
- `pub fn waitFor(fd, events: i16, timeout_ms: i32) Error!bool` : the central poll loop. Polls five fds:
  1. `fd` for `events`;
  2. `sys.sigfd` (POLLIN): ready -> `sys.drainSignals()` and **`error.Cancel`**;
  3. `sys.key_fd` only when a tick hook is installed and `fd != key_fd`: ready -> `sys.keyTick()`,
     else `sys.maybeTick()` runs; HUP/ERR/NVAL on it removes it (no busy loop on a dead terminal);
  4. `sys.eventPoll()` (re-read every iteration): ready -> `sys.runEvent()`; a false return disables it
     for the rest of this wait;
  5. `sys.winch_fd`: ready -> `sys.drainResize()`.
  Order of checks after poll returns > 0: keys, event, signal (returns Cancel), resize, then the target fd
  (returns true). Deadline is absolute (`nowNs + max(timeout,0) ms`); remaining time is rounded **up**
  (`divCeil`) so a wait never ends early; with a tick hook the poll slice is capped at `sys.tick_ms`, and
  `sys.settleDue()` / `sys.settleMs(slice)` run before each poll. Poll timeout 0 with slice == remaining
  -> returns false (timed out); a shorter slice -> `maybeTick()` and loop. EINTR -> loop; other poll
  errors propagate. `timeout_ms < 0` never times out.
- `pub fn connect(u: Url) Error!sys.fd_t` : `socket(AF_INET, SOCK_STREAM|CLOEXEC)`; set O_NONBLOCK;
  `connect`; on EINPROGRESS `waitFor(fd, POLLOUT, connect_ms)` (false -> `Connect`), then `SO_ERROR`
  (non-zero -> `Connect`); any other connect failure -> `Connect`; restore blocking flags; set
  `TCP_NODELAY`; when `u.tls`, `tls.connect(fd, u.name)` with errors mapped 1:1 (Cancel, Closed, Timeout,
  Tls). `errdefer close(fd)`. Ctrl-C during connect surfaces as `Cancel`.
- `pub fn send(fd, u: Url, method, path, key: ?[]const u8, body: []const []const u8, keep: bool) Error!void`
  writes, in this exact order and spelling:
  ```
  {method} {u.base}{path} HTTP/1.1\r\n
  Host: {host}\r\n                     (u.name when the port is the scheme's default, else "name:port")
  User-Agent: awl\r\n
  Accept: {accept}\r\n                 (application/json when api_head != ""; */* for GET; else text/event-stream)
  Content-Type: application/json\r\n
  Content-Length: {sum of body segment lengths}\r\n
  Connection: {keep-alive|close}\r\n
  {api_head}                           (when non-empty; already CRLF-terminated lines)
  Authorization: Bearer {key}\r\n      (when key != null; written as three separate writes: any length)
  \r\n
  {body segments back to back}
  ```
  The fixed head is formatted into 1024 bytes: overflow -> `error.Http` (a very long base+path). GET
  requests still carry `Content-Type` and `Content-Length: 0`. TLS: all writes go to `tls.writeAll`, then
  one `tls.flush()`; errors -> `Closed`.
- `pub const Response = struct { fd, tls=false, buf: [16K]u8, pos, end, status: u16 = 0, chunked,
  left: ?usize, done, crlf, line: Buf(64 MB), carry, html, close, location_b: [2048]u8, location_n,
  retry_ms: ?u64 }` with:
  - `pub fn waitMs(v: []const u8, unit: u64) ?u64` (static): a non-negative decimal like `30` or `1.5` in
    `unit` ms. Null for empty, a leading `.`, a second `.`, any non-digit. Integer part saturates and is
    capped at `1 << 40`; fraction digits add `digit * (unit / 10^k)` with integer division. Used by llm
    `hintMs` too.
  - `pub fn readHead(self) Error!void` : status line must be >= 12 bytes and start with `HTTP/1.`;
    `status = parseInt(st[9..12])`; `close = (st[7] == '0')` (HTTP/1.0). Headers until an empty line,
    names compared case-insensitively, values trimmed of space/tab: `transfer-encoding` containing
    `chunked` (case-insensitive substring); `content-length` (unparsable -> null); `connection`
    containing `close` (sets close true/false, so `Connection: keep-alive` on a 1.0 reply clears it);
    `content-type` containing `html`; `retry-after-ms` via `waitMs(val, 1)` (wins over Retry-After
    whichever comes first); `retry-after` via `waitMs(val, 1000)` (a date or garbage keeps the previous
    value); `location` copied when <= 2048 bytes. Lines without `:` are skipped. If chunked,
    `left = 0`. A header line longer than the 16 KB buffer -> `error.Http`; EOF inside the head ->
    `Closed`.
  - `pub fn body(self) Error!?[]const u8` : the next run of decoded body bytes (a slice into `buf`, valid
    until the next call), null at the end. Chunked: reads the previous chunk's CRLF, the size line
    (hex, extension after `;` ignored, spaces trimmed; bad hex -> `Http`); size 0 -> `done`, then the
    trailer lines up to the empty line (an error there sets `close = true` instead of failing).
    `Content-Length: 0` -> done at once. EOF: `done = true`, `close = true`; an error (`Closed`) if
    chunked or a length was still owed; otherwise the normal end of a close-delimited body.
  - `pub fn nextLine(self) Error!?[]const u8` : next body line without `\n` and a trailing `\r`; the last
    unterminated line is returned too; valid until the next call (kept in `line` with `carry` =
    consumed prefix, compacted at the next call).
  - `pub fn reusable(self) bool` : `done and !close and pos == end and (chunked or left != null) and
    (!tls or tls.pending() == 0)`.
  - `pub fn deinit(self)` : closes `fd` unless it was set to -1 (kept), frees `line`.
  - private `fill` (compacts the buffer when full, then either `tls.read` or
    `quickAck` + `wait(fd, idle_ms)` (false -> `error.Timeout`) + `sys.read`), `rawLine`, `consume`.

### OS facilities
socket, fcntl(F_GETFL/F_SETFL O_NONBLOCK), connect, poll, getsockopt(SO_ERROR), setsockopt(TCP_NODELAY,
TCP_QUICKACK), read, write, close. Wire: HTTP/1.1 requests; responses 1.0/1.1 with Content-Length,
chunked or close-delimited bodies; SSE line framing.

### Zig techniques
Error-set union (`||`), optional payload capture (`if (self.left) |*l|`), `for ... else` as an expression
(parseUrl suffix search), `std.fmt.bufPrint` into stack/global buffers, `std.mem.copyForwards` for
overlapping compaction, saturating ops (`*|`, `+|`, `-|`), `std.math.divCeil`, slices that alias a
struct's own buffer (`body()` result), `std.ascii.indexOfIgnoreCase`, `@bitCast` for sockaddr and O flags,
`std.mem.asBytes`. `Response` is ~18 KB on the stack and holds a 64 MB virtual `Buf`.

### Tests (3)
1. "parseUrl": ports, ip, host, base rules (`/run/7` -> `/run/7/v1`, `/v1beta/openai` kept,
   `.../endpoints/openapi` kept), https default port and `named`, `https://localhost:8443`, BadUrl for
   `ftp://x`, `http://bad_host`, `http://:80`.
2. "a response reads the same wherever the network splits it": one SSE payload delivered chunked (chunks
   ending mid-line and mid-CRLF, a chunk extension, a 1-byte chunk), with Content-Length, and
   close-delimited over HTTP/1.0; each wire is split at **every** byte offset into two packets over an
   `AF_UNIX SOCK_SEQPACKET` socketpair; the decoded lines must be identical every time.
3. "Retry-After and retry-after-ms": 10 header cases (seconds, fraction, 0, ms wins both orders, a date ->
   null, `-5`, `.5` -> null, a 23-digit number -> `1 << 40`, none).

### Must keep (byte-for-byte)
- The request head above. tests/fake_sse.py logs `_path` and `_auth`; tests/fake_gcp.py requires
  `Authorization: Bearer tok-gcp` and records `X-Goog-User-Project`. e2e asserts
  `_path == "/v1/projects/proj-1/locations/global/endpoints/openapi/chat/completions"`.
- Keep-alive behaviour (`--keepalive 1` runs count connections through `_conn`).
- e2e retry tests (`retry 1/5 in 1.5 s (the server's wait)`) depend on `retry_ms` values from here; the
  sentence itself is agent.zig's.
- `idle_ms` semantics (AWL_TIMEOUT) and the 15 s connect bound.

### Blood notes (UNVERIFIED unless said)
- `pkg/http` has a full client stack, `http.SseParser`, `h1/chunked.blood ChunkedDecoder`. Its client has
  its own reactor and pool; awl needs every wait to pass through one loop that also watches the signal fd,
  the keyboard, the resize fd and the UI tick, so the port should keep awl's own small client and at most
  borrow `ChunkedDecoder`. The header set and keep-alive rules above are simpler to reproduce directly
  than to coax out of a general client.
- `std.sys.Net`: `connect_start(addr) -> std.os.TcpConnectStart`, `connect_finish(fd)`,
  `set_nonblocking(fd, on)`, `send(fd, bytes)`, `recv_upto(fd, mut into, max)`, `shutdown_write(fd)`,
  `close(move fd)`. There is `shutdown_write` but I saw no full `shutdown(SHUT_RDWR)` (llm needs it), and no
  TCP_NODELAY / TCP_QUICKACK setter in the service listing; these need FFI or the sys cluster's own layer.
- `std.sys.Poll` is a registration-based poller (`open`, `register(mut p, fd: i32, token, interest)`,
  `wait(mut p, mut out, timeout_ns: Option<u64>) -> u64`); `waitFor` maps to one poller with up to five
  registrations, or to a raw `poll(2)` binding.
- `waitMs` ported and VERIFIED (section 12.3).
- Blood integer `+ - *` trap on overflow by default: every Zig saturating operator in this file needs an
  explicit clamp.

### Size / risk
~380 lines. Medium-high: `waitFor` is the scheduling heart of the program and couples to sys/ui; the
response reader must survive test 2 (every split point).

---

## 4. llm.zig (1571 lines)

### Purpose
The OpenAI-compatible chat client: POST `/chat/completions` with `stream: true` (the body is built by
agent.zig), parse the SSE stream into a `Turn` (content, reasoning, up to 16 tool calls, usage), keep the
connection alive between requests, classify failures (status, retry hint, spent quota, template error,
error event), stop runaway replies (thinking cap, repetition detection), list models, and recognise a tool
call the model wrote as text.

### Constants
`max_id = 1 << 20`, `max_calls = 16`, `rep_args = 256 << 10`, `rep_block = 200`, `rep_copies = 4`,
`rep_span = 4096`, `rep_span_short = 16384`, `rep_max = 8192` (private), `rep_every = 512` (private),
`rep_needle = 32` (private), `max_idle_ns = 30 s` (private),
`need_key = "the server wants a key: export AWL_KEY=YOUR_KEY"`.

### Globals
| name | role |
|---|---|
| `pub var think_max: usize = 0` | AWL_THINK_MAX in bytes (tokens * 4); 0 = off |
| `pub var repeat_on = true` | AWL_REPEAT |
| `scratch: [256 * 1024]u8` | arena for one event's JSON parse |
| `pub var detail: [512]u8`, `pub var detail_len: usize` | what the server said for the last failure (redacted, cut to 512) |
| `pub var last_status: u16 = 0` | HTTP status of the last non-200 (0 otherwise) |
| `pub var retry_ms: ?u64 = null` | wait the last failure asked for (header, else text hint) |
| `pub var spent = false` | quota/credit used up: no retry |
| `pub var template_err = false` | body contained `Jinja Exception` |
| `pub var err_event = false` | the failure was an `error` event in the stream |
| `pub var lasting = false` | the same request fails again (id/name over 1 MB) |
| `key: []const u8 = ""` | key of the request in progress, for masking in `setDetail` |
| `kept_fd = -1`, `kept_epoch`, `kept_at`, `kept_tls`, `kept_port`, `kept_host_b: [256]u8`, `kept_host` | the kept-alive connection and what it was opened for |
| `said.S.b` (function-static `Buf(4096)`) | storage of `said()`'s result |

### Public types
```zig
pub const Cfg = struct { url: http.Url, key: ?[]const u8 = null, model: []const u8 = "" };
pub const Small = struct { m: Buf = Buf.init(max_id), n: usize = 0,
    pub fn get(*const Small) []const u8; pub fn add(*Small, []const u8) bool; pub fn clear(*Small) void };
pub const Call = struct { id: Small, name: Small, args: Buf(32 MB), rep_next: usize = 0, sig: Buf(1 MB) };
pub const Turn = struct {
    content: Buf(32 MB), reasoning: Buf(32 MB), calls: [max_calls]Call, n: usize = 0,
    prompt_tokens, completion_tokens, cached_tokens: u64 = 0, reasoning_bytes: usize = 0,
    length_cut, overflow, think_cut: bool = false,
    repeat: Where = .none, repeat_block: usize = 0, repeat_cut: usize = 0,
    rep_next: [2]usize = .{ rep_span, rep_span }, first_ns, last_ns: u64 = 0, reasoning_tokens: u64 = 0,
    pub fn reset(*Turn) void };
pub const Where = enum { none, reasoning, content, bash, args };
pub const Loop = struct { block: usize, start: usize };
pub const ModelInfo = struct { id: []const u8, ctx: u64, vision: ?bool = null };
pub const TextCall = struct { format: []const u8, name: []const u8 };
pub const Error = http.Error || error{ Status, Server, Budget };   // Budget is raised by agent.zig
```
`Small.add` returns false and adds nothing when the total would pass `max_id`; `Small.n` mirrors the
length because callers read it as a field. `Turn.reset` resets only `calls[0..n]` and every scalar.
`Where`'s integer values matter: `stuck` indexes `rep_next` with `@intFromEnum(w) - 1`
(reasoning = 0, content = 1).

### Public functions
- `pub fn said() []const u8` : a display form of `detail`. If `detail` holds `"message"` after its first
  `{`, and the value is a JSON string: result = text before the `{` + the unescaped message, both run
  through `fit.addRow(.., maxInt)` (which flattens newlines/control bytes to spaces, per the test), trimmed
  of ` \r\n`, re-scanned by `redact` when on. Otherwise `detail` unchanged. A truncated string still
  yields its prefix. A non-string message leaves detail as is. Result lives in a static buffer.
- `pub fn stream(cfg: Cfg, body: []const []const u8, t: *Turn) Error!void` :
  1. Clears `last_status`, `retry_ms`, `spent`, `template_err`, `err_event`, `lasting`; sets `key`.
  2. `request(cfg, "POST", "/chat/completions", body)`; `defer release`.
  3. Non-200: reads the body into a 4096-byte Buf prefixed `HTTP {d}: ` (stops when full),
     `setDetail`, `last_status = status`, `retry_ms = header value orelse hintMs(body)`,
     `spent = quotaGone(body)`, `template_err = body contains "Jinja Exception"`; `error.Status`.
  4. 200: for each body line: remember the first non-empty line (200 bytes) for diagnostics; skip lines
     not starting with `data:`; count events; `data = trim(line[5..], " ")`. `[DONE]`: if the body has a
     framed end (chunked or length), drain it with `http.idle_ms` temporarily 250 ms (restored by defer;
     a Cancel during the drain propagates, other errors just stop draining), then stop. Otherwise
     `event(data, t)`; stop when `t.overflow`, `t.think_cut` or `t.repeat != .none` (the connection is
     then not reusable, so it is shut down, which makes the server stop generating).
  5. No `data:` line at all -> detail `the server sent no event stream (not SSE): {first line}` and
     `error.Server`.
- `pub fn looping(b: []const u8) ?Loop` : see "Repetition" below.
- `pub fn pickModel(cfg, want: ?[]const u8, out: []u8) Error!ModelInfo` : `models()` into up to 1024
  entries; default pick = first listed; when `want` is given: the listed model with that id, else `want`'s
  ctx/vision are taken from a single-model listing (or 0/null with several). **Quirk**: when `want` is not
  listed the returned id is still `l[0].id` (the caller uses its own `want` string). The id is copied
  into `out` (cut to its size). Indexing `l[0]` assumes a non-empty list (`parseModels` guarantees it).
- `pub fn models(cfg, ids: *Buf, out: []ModelInfo) Error![]ModelInfo` : GET `/models`, whole body into a
  16 MB Buf, `last_status = status`, non-200 -> `error.Status`, else `parseModels`.
- `pub fn textToolCall(text: []const u8) ?TextCall` : see "Text tool calls" below.

### Private helpers, by job

**Failure text**
- `setDetail(s)` : replaces every occurrence of the current `key` (only when it is >= 8 bytes) with
  `[REDACTED]`, then `redact.scan` (when on), then cuts to 512 bytes. Private (buf.zig mentions it in a comment only).
- `quotaGone(body)` : true when the body contains any of `"insufficient_quota"`, `"usage_limit_reached"`,
  `"credit_balance_exhausted"`, `"organization_usage_limit_exceeded"`, `"usage_not_included"` (each with
  both quotes) or `UsageLimitError"` (closing quote only).
- `hintMs(text)` : after the first case-insensitive `try again in ` or `retry in `, one or more
  `<digits and dots><unit>` parts where unit is `ms` (1), `s` (1000), `m` (60000), `h` (3600000); summed
  with saturation; each number through `http.Response.waitMs`. Null when no part parses (`5 minutes`
  fails: a space follows the number). A number that ends the text gives nothing.

**Connection reuse**
- `bootNs()` : `clock_gettime(CLOCK_BOOTTIME)` (counts suspend).
- `open(u)` : reuse `kept_fd` when tls flag, port and `host` string match, the TLS epoch is unchanged (for
  https), it has been idle < 30 s and `idle(fd)` (a zero-timeout poll shows nothing readable); otherwise
  `drop()` and `http.connect(u)`, recording the new connection (host copied, cut to 256 bytes).
- `idle(fd)`, `drop()`, `shut(fd)` (`shutdown(SHUT_RDWR)` then close: forked children hold copies of the
  socket, so close alone would leave the server generating).
- `release(r)` : if `r.fd == kept_fd and r.reusable()` -> keep (`r.fd = -1`, `kept_at = bootNs()`), else
  forget `kept_fd` if it was this one, `shutdown`, and let `deinit` close.
- `request(cfg, method, path, body)` : `open` + `sendHead`; on failure with a **reused** connection,
  status still 0 and error `Closed` or `Sys` (EPIPE/ECONNRESET), retry exactly once on a new connection.
- `sendHead` : `http.send(.., keep = true)` then `readHead`.

**Event parsing** (`event(data, t) Error!void`)
- Calls `agents.beat()` first.
- Parses `data` as `Chunk` with unknown fields ignored, into `scratch` (or a page-allocator arena when
  `data.len * 4 > 256 KB`). Any parse failure (including invalid UTF-8 in a string, an `index` that is
  negative or does not fit usize) -> `setDetail(data)`, `error.Server`.
- `Chunk` shape (every field optional unless noted):
  `choices[]: { delta: { content, reasoning_content, reasoning: Str; tool_calls[]: { index: Int(usize),
  id: Str, function: { name, arguments: Str }, extra_content: { google: { thought_signature: Str } } } },
  finish_reason: Str }`, `usage: { prompt_tokens, completion_tokens: Int(u64) default 0;
  completion_tokens_details: { reasoning_tokens }, prompt_tokens_details: { cached_tokens },
  prompt_cache_hit_tokens }`, `error: { message: Str }`. `null` is accepted wherever a field is optional.
- `error` present -> detail = message (or the whole event), `err_event = true`,
  `retry_ms = hintMs(data)`, `spent = quotaGone(data)`, `error.Server`.
- `usage`: every count clamped to `maxInt(u32)` (`tokenCount`); `prompt_cache_hit_tokens` overrides
  `prompt_tokens_details.cached_tokens`.
- Per choice: timestamps (`last_ns`, and `first_ns` once) only when the delta has a non-empty tool_calls
  list, non-empty reasoning or non-empty content. Reasoning = `reasoning_content orelse reasoning`:
  appended, `ui.reasoning(s)`, `think_cut` when `think_max > 0 and reasoning_bytes > think_max and no
  call and no content` (returns at once), then `stuck(.reasoning)`. Content (non-empty only): appended,
  `ui.content(s)`, `stuck(.content)`.
- Tool-call delta index: explicit `index` if present; else 0 for the first call; else a new call when
  (`new_id`: a non-empty id that differs from the last call's non-empty id) or (`new_name`: this delta has
  a non-empty name and the last call already has one); else the last call. `i >= 16` -> `overflow = true`
  and return (nothing stored). `t.n = max(t.n, i + 1)` (sparse indexes create empty calls before them).
  The id is stored only if the call has none yet; the signature is appended; name pieces are appended
  (`Small.add`), arguments appended and `stuckCall` checked; `ui.forming(name, args.len)` on every delta
  with a `function`. An id or name that would pass 1 MB -> detail `a tool call id or name longer than
  1 MB`, `lasting = true`, `error.Server`.
- `finish_reason == "length"` -> `length_cut = true`.

**Repetition** (AWL_REPEAT)
- `stuck(t, b, w)` : only when `repeat_on`, no call started and `b.len >= t.rep_next[k]`; next look at
  `len + 512`. If `looping(b)`: keep `start + block` bytes, then extend the cut forward up to 64 bytes
  until just after ASCII whitespace (if none in 64, undo the extension), then past any UTF-8 continuation
  bytes; `repeat_cut += dropped`, truncate, set `repeat = w`, `repeat_block`.
- `looping(b)` : needs `len >= 4096`. Needle = last 32 bytes. Search backwards (up to 256 tries, within
  the last 8192 + bytes, an earlier copy must start >= 200 bytes before the needle) for the needle; the
  distance `p` is a candidate period. `span = max(4 * p, 4096)`; the tail of `span` bytes must be
  `p`-periodic. If it is: find the smallest period `q < 200` of that tail; when one exists the block is
  made of a short unit, and it is a loop only if `len >= 16384` and the last 16384 bytes are
  `q`-periodic. Then extend `start` backwards while `b[s-1] == b[s-1+p]`. Returns `{block = p, start}`.
- `stuckCall(t, call)` : `argv_max = 32 * pageSize` (131072 on 4 KB pages); floor = `min(argv_max,
  rep_args)` for `bash`, else `rep_args`; looks only when `len >= max(floor, call.rep_next)`, next look
  at `len + 4096`. With a loop: `.bash` if the tool is bash and `tooLarge(args, argv_max)`; else `.args`
  if the looping run is >= 256 KB; else nothing. Nothing is cut.
- `tooLarge(args, limit)` : walks the top-level JSON object to the `"command"` key (skipping other
  values with `valueEnd`), then counts decoded characters of that string (`\uXXXX` = 1, `\x` = 1) until
  the closing quote; true once `limit` is reached.

**Model listing** (`parseModels(body, ids, out)`)
- Shape: `data[]: { id: Str (required), max_model_len, context_length: Int(u64), architecture: Arch }`,
  `models: ?[]{ name, model: Str default "", capabilities: Says }` (llama.cpp). Empty `data` or a parse
  failure -> `error.Server`.
- id: a leading `models/` is stripped (Gemini). `ctx = max_model_len orelse context_length orelse 0`.
- vision: `architecture.input_modalities` (OpenRouter) if it says; else the `capabilities` of the
  `models` entry whose `name` or `model` equals the id (or the only entry when both lists have one item).
- `Says` custom parser: not an array -> skipped, null. An array: starts `false`; any non-string element
  makes it null (and stays null); a string equal to `image`, `multimodal` or `vision` makes it true unless
  already null. `Arch`: an object -> its `input_modalities` through `Says`, other keys skipped; any other
  type -> skipped, null.

**Text tool calls** (`textToolCall` and helpers `hermesCall`, `jsonCall`, `coderCall`, `callName`,
`field`, `inOpen`, `skipBlank`, `skipWs`, `valueEnd`, `ident`). Pure string code, ~270 lines; port it
line for line and reuse the test table. Format strings returned: `tool_call`, `tool_call+function`,
`tool_call+glm`, `tool_calls+args`, `function`, `json`. Outline:
1. Trim trailing whitespace; drop one trailing `</think>` and trim again.
2. `<tool_call>`: from the last opener backwards (at most 4 tries, and earlier openers only when the reply
   ends with `</tool_call>`): `hermesCall(after, last)`.
3. Mistral v11: last `[TOOL_CALLS]`, then `[ARGS]`, name between them (trimmed of space/tab, an
   identifier), and a JSON object that ends exactly at the end.
4. Reply ends with `</function>`: Qwen3-Coder block rules (first `<function=` after the previous
   `</function>`; or, when the inner text ends with `</parameter>` and the previous `</function>` is
   inside an open parameter, the last `<function=` that starts a line or follows `<tool_call>`); returns
   null if neither applies (no fall-through to JSON).
5. JSON: strip one trailing code fence; the text must end with `}` or `]`; walk lines from the last
   upward; a line whose first non-blank byte (after optional `[TOOL_CALLS]` and/or `<|python_tag|>`) is
   `{` or `[` and whose value ends exactly at the end of the text is the candidate: `jsonCall`.
- `callName(obj, need_args, depth)` : top-level `"name"` (or, once, inside a top-level `"function"`
  object), a quoted identifier; not a schema (`"description"` present, or `"parameters"` object with
  `"properties"` or `"type": "object"`); `need_args` requires `"arguments"` or `"parameters"`.
- `valueEnd(s, i)` : end of the JSON value at `i` (string with escapes; object/array by bracket depth
  with strings skipped, brackets not matched by kind; bare word up to `,}] \t\r\n`); null if cut short.
  Note `depth -= 1` on `usize` cannot underflow because the first byte is an opener.
- `ident(s)` : 1..64 bytes of alphanumerics, `_`, `-`, `.`.

### Imports actually used
`jint.Int`, `jint.Str`; `http.Url`, `http.Error`, `http.Response` (+ `.waitMs`, `.status`, `.retry_ms`,
`.chunked`, `.left`, `.fd`, `.reusable`, `.body`, `.nextLine`, `.readHead`, `.deinit`), `http.connect`,
`http.send`, `http.idle_ms`; `sys.fd_t`, `sys.check`, `sys.close`, `sys.nowNs`; `tls.epoch`;
`ui.reasoning`, `ui.content`, `ui.forming`, `ui.quiet` (tests); `Buf`, `buf.str` (tests); `redact.on`,
`redact.marker`, `redact.scan`; `fit.addRow`; `agents.unquote`, `agents.beat`.

### OS facilities
poll (zero timeout), shutdown(SHUT_RDWR), clock_gettime(CLOCK_BOOTTIME), page size. Wire: OpenAI chat
completions SSE (`data: {json}` lines, `data: [DONE]`), GET `/models` in OpenAI, vLLM
(`max_model_len`), OpenRouter (`context_length`, `architecture.input_modalities`), llama.cpp (`models[]
.capabilities`) and Gemini (`models/` prefix, `extra_content.google.thought_signature`) dialects.

### Zig techniques
- `std.json.parseFromSliceLeaky(T, alloc, data, .{ .ignore_unknown_fields = true })` into nested
  anonymous structs with defaults, plus custom `jsonParse` hooks using the token stream
  (`peekNextTokenType`, `skipValue`, `next`). Strict UTF-8 validation of strings by std.json is relied on
  (a test requires `"a\xffb"` to be refused), as is surrogate-pair decoding (`\ud83d\ude00`), `\u0000`
  inside an id, and duplicate/unknown field tolerance.
- `FixedBufferAllocator` over a static 256 KB scratch, with an `ArenaAllocator` fallback for big events.
- Function-local static (`const S = struct { var b = ...; }`).
- `[_]Call{.{}} ** max_calls`: 16 calls each with three lazily-mapped virtual buffers (32 MB, 1 MB, 2 x
  1 MB): in Blood plain growable `Bytes`/`Vec<u8>` with explicit length caps.
- Returning anonymous struct types; optional chaining (`orelse`, `if (x) |y|`); labelled `while ... :
  (end = i)` continue expressions; saturating arithmetic (`-|`, `+|=`); `@intFromEnum`; comptime string
  concatenation and `inline for` in tests only.
- Slices of the input returned from `textToolCall` (`name` points into `text`).

### Tests (16)
1. `said`: 7 cases (escaped quotes, truncated message, `\n` flattened, control/C1 escapes blanked, HTML
   passthrough, non-string message, a key split by a `\u005f` escape still masked).
2. `tooLarge`: 8 cases.
3. `textToolCall`: ~75 positive/negative cases plus 24 odd short inputs that must not read out of bounds.
4. `parseModels` vision: llama.cpp capabilities, OpenRouter modalities, plain listing, string
   `architecture`, `models: null`, non-string capabilities.
5. `quotaGone`: 4 positives, 3 negatives.
6. `hintMs`: 8 cases.
7. `event` accumulation: split content with `\u00e9`, split tool calls with and without index, usage,
   cached tokens both ways, u64 overflow values clamped to 4294967295, Gemini whole calls with empty ids
   and a signature, `reset`.
8. `looping`: a 235-byte paragraph x20 (block and start exact), mid-copy end, short sentence below/above
   16 KB, JSON array of one object, dashes, blank grid, a 2000-byte block x4 vs x3, log lines, zero rows,
   numbered tables/code, copies then moved on, pseudo-random text.
9. A looping stream stops (reasoning and content): exact kept text, detection latency bound, mid-character
   cut keeps valid UTF-8, no check after a call started, none with repeat off.
10. First/last token timestamps.
11. A 305-byte id stays whole and names one call.
12. Id/name over 1 MB fails (also 10 MB), exactly 1 MB kept, a name in pieces held to the limit.
13. Sixteen calls, a seventeenth, interleaved and sparse indexes, late id, empty id, bad indexes
    (`-1`, 23 digits -> Server; `4000000000` -> overflow).
14. Id with quotes/backslash/newline/NUL/non-ASCII round-trips through `buf.str`; invalid UTF-8 refused.
15. Bash loop needs an oversized command; respects off; `rep_next` resets.
16. Arguments repeating for `rep_args` bytes stop the reply for write/edit/mcp/bash; just-under-floor runs
    and non-periodic long runs do not.

### Must keep (byte-for-byte)
- Detail texts: `HTTP {d}: {body}`, `the server sent no event stream (not SSE): {first line}`,
  `a tool call id or name longer than 1 MB`, `need_key`. e2e greps `model error: HTTP 500: .*Jinja
  Exception: bad role`, `model error: HTTP 422: .*unknown field top_k`, `model error: HTTP 400`,
  `failed (Rate limit reached. Please try again in 1.5s.); retry 1/5 in 1.5 s (the server's wait)`,
  `wants a key` ... `AWL_KEY` (the surrounding words are agent.zig/main.zig's, the parenthesised part is
  `said()`/`detail`).
- All numeric thresholds above (e2e has timing/latency assertions on the repeat stops; unit tests pin
  exact block lengths and kept text).
- The 512-byte detail cut happens after redaction.
- Keep-alive: reuse rules, the one silent retry on a stale kept connection, the 250 ms drain after
  `[DONE]`, shutdown-before-close.
- Request path `/chat/completions` and `/models` appended to `Url.base`.

### Blood notes
- `std.json` has derive-based decode (`@derive(std.Json)`, `decode<T>`), a zero-copy `Cursor`
  (`get_field`, `opt_str`, `opt_u64`, `next_elem`, `next_field`, `raw`, `as_str`, `kind`, `skip_value`)
  and a `Value` DOM. The `Chunk` shape is easiest with `Cursor` walking (unknown fields ignored for free,
  `null` handling explicit). UNVERIFIED: whether `as_str` rejects invalid UTF-8 and lone surrogates the
  way Zig does (tests 7 and 14 need: invalid bytes refused, surrogate pairs decoded, `\u0000` kept).
  `Int`'s leniency (`"12"`, `12.0`) must be hand-written on top of `raw()`.
- `str` in Blood is UTF-8; ids, arguments and content are arbitrary bytes from a server until validated:
  hold them as `std.bytes.Bytes` / `Vec<u8>`, not `str`.
- `pkg/http` has `SseParser`; awl's SSE handling is 10 lines over `nextLine` and has its own tolerance
  (comments, `data:` without a space), so reuse is not worth it.
- `pkg/fuzzy`, `pkg/regex` are not needed here.

### Size / risk
~900 lines of Blood for code + a large test port. High: the event state machine and `looping` are exact
algorithms with exact tests; JSON leniency must match; `textToolCall` is long but mechanical.

---

## 5. auth.zig (221 lines)

### Purpose
Decide which bearer key goes to the model server and keep an expiring token fresh. A key is fixed
(`AWL_KEY`, or the Omarchy gateway key for loopback servers only) or the first line printed by a shell
command (`AWL_KEY_CMD`, or an account's `token_cmd`), refetched 5 minutes before an assumed 30-minute
expiry and on a 401. Also provides `run`, the "run a user command with /bin/sh and capture it" helper
that quota.zig reuses.

### Globals
| name | role |
|---|---|
| `pub var google = false` | server name ends with `.googleapis.com` (agent checks Gemini thought signatures) |
| `tok_b: [8192]u8`, `tok_n` | the current token |
| `expires: i64 = 0` | wall seconds when the token is taken to expire |
| `source: enum { fixed, cmd } = .fixed` | where the key comes from |
| `pub var default_cmd: ?[]const u8 = null` | token command when AWL_KEY_CMD is unset (set by `quota.vertexUrl`) |
| `pub var detail: []const u8 = ""`, `detail_b: [600]u8` | why the last fetch failed |

### Public API
- `pub fn init(u: http.Url, key: *?[]const u8, gateway: ?[]const u8) bool` : sets `google`. Priority:
  `AWL_KEY` (fixed). Else if `AWL_KEY_CMD` or `default_cmd`: source = cmd, fetch now (false on failure),
  key = token. Else key = `gateway` only when the URL is local (`!u.named and u.ip[0] == 127`: any
  127.x.x.x or `localhost`), otherwise null. `GEMINI_API_KEY` is deliberately never read.
- `pub fn fresh(key: *?[]const u8, force: bool) bool` : fixed source -> returns `!force` (a forced
  refresh of a fixed key cannot help). cmd source: no-op true when not forced and
  `wallSec() < expires - 300`; else fetch; on failure false and the key stays.
- `pub fn refreshable() bool` : `source != .fixed`.
- `pub fn run(cmd: []const u8, out: []u8, err: []u8, err_n: *usize) ?usize` : fork; child: `setsid()`,
  stdin `/dev/null`, stdout/stderr to pipes, `sys.unblockAll()`, `execve("/bin/sh", {"/bin/sh", "-c",
  cmd}, sys.childEnvp(sys.envp, ..))` (awl's own environment through `childEnvp`, up to 1024 entries),
  `exit_group(127)` if exec fails. Parent: poll both pipes plus `sys.sigfd` with a 60 s total budget;
  stdout into `out` (excess read into a junk buffer and dropped), the start of stderr into `err`. Ctrl-C
  (drains signals), timeout or a poll error -> `kill(-pid, SIGKILL)`. Always `wait4`. Null when not ok or
  the raw wait status != 0 (any non-zero exit or signal). `cmd` is limited by the 4096-byte `sys.z`
  buffer. Runs **outside the sandbox**, as the user.

### Private helpers
- `fail(fmt, args) bool` : formats into `detail_b` (fallback text `could not get a token`), returns false.
- `fetch()`, `fromCmd(cmd)` : runs the command with a 400-byte stderr capture; failure -> detail
  `` `{cmd}` failed: {stderr trimmed of " \r\n"} ``; token = first line trimmed of ` \r\t`; empty ->
  `` `{cmd}` printed no token: {stderr} ``; `expires = now + 1800`.

### Imports used
`sys.getenv`, `sys.wallSec`, `sys.close`, `sys.z`, `sys.unblockAll`, `sys.childEnvp`, `sys.envp`,
`sys.nowNs`, `sys.check`, `sys.sigfd`, `sys.drainSignals`, `sys.read`; `http.Url` (fields `name`, `named`,
`ip`), `http.parseUrl` (tests only).

### OS facilities
pipe2(O_CLOEXEC), fork, setsid, open `/dev/null`, dup2, execve `/bin/sh`, exit_group, poll, read,
kill(-pgid, SIGKILL), wait4. External program: `/bin/sh -c CMD`.

### Zig techniques
Raw fork/exec with stack-built argv/envp of NUL-terminated pointers, `comptime` format strings,
anonymous enum type for `source`, `std.mem.copyForwards` for the in-place token move.

### Tests (3)
1. `init`: AWL_KEY wins; gateway key only for this machine; a Google host gets nothing from
   `GEMINI_API_KEY`; `google` flag.
2. Gateway key for `127.0.0.1`, `localhost`, `127.0.0.2`; not for `api.example.com`,
   `127.0.0.1.example.com`, `192.168.1.5`.
3. `AWL_KEY_CMD`: first line taken (`printf 'tok-1\nignored\n'`), `refreshable`, forced refresh, a
   failing command (`echo oops >&2; exit 3`) -> false with `oops` in `detail`.

### Must keep
- The two detail formats; main.zig prints `no token for {name}: {detail}`.
- e2e 2c4: `AWL_KEY_CMD` is run at start and again after a 401 (the test counts invocations via a file).
- Gateway-key locality rule (security).
- 60 s limit, Ctrl-C kills the process group, stdin is `/dev/null`.

### Blood notes (UNVERIFIED)
`std.sys.Process.run(cmd: std.sys.Command) -> std.sys.Output fails { IoError, Nonzero }` and
`run_status` exist, with spawn attributes for setsid/pgroup (`SPAWN_SETSID`), cwd and env, plus
`std/sys/sh.blood`. Whether a run can be bounded by a deadline and interrupted by awl's signal fd while
capturing two capped streams was not checked; `std.sys.RunBudget` suggests limits exist. If not, a raw
fork/pipe/poll path through the sys cluster's FFI is needed.

### Size / risk
~170 lines. Medium: all of the risk is in `run`.

---

## 6. agy.zig (509 lines)

### Purpose
Glue for the `agy` tool: Antigravity's own CLI run unmodified as a subagent in headless JSON mode. This
file finds a trustworthy `agy` binary (never via PATH, never one the model's commands could write, never
awl itself), validates conversation ids and model names, tracks the user's model choice, builds the argv,
parses agy's JSON result, and writes the report the model sees. Spawning and the 30-minute limit are in
tools.zig.

### Globals
| name | role |
|---|---|
| `pub var path: [:0]const u8 = ""`, `path_b: [4096]u8` | the agy to run, "" for none (the tool is then not offered) |
| `pub var why_not: []const u8 = ""`, `why_b: [700]u8` | why none is used (for /agy and quota doctor) |
| `session_set: bool`, `session_model`, `session_model_b: [200]u8` | the model set by `/agy model` for this session |

Constants: `pub const max_prompt = 100 * 1024`, `pub const timed_out: u32 = 124`.

### Public API
- `pub fn find() void` : resets `path`, `why_not`. `AWL_AGY`: `off` -> `why_not = "AWL_AGY=off"`; empty or
  relative -> `AWL_AGY must be an absolute path or off, not "{v}"`; else `take(v)`, and if that fails
  without its own reason: `AWL_AGY={v}: no such program`. Unset: tries `$HOME/.local/bin/agy` (HOME must
  be absolute), `/usr/local/bin/agy`, `/usr/bin/agy`, first that `take`s. A later candidate succeeding
  leaves an earlier candidate's `why_not` in place (harmless: `path` is set).
- `pub fn validConversation(c) bool` : 1..200 bytes, not starting with `-`, only alphanumerics and
  `- _ . :`.
- `pub fn validModel(m) bool` : 1..200 bytes, first byte alphanumeric, only alphanumerics and
  `- _ . : /`.
- `pub fn setModel(m: ?[]const u8) bool` : null -> back to `AWL_AGY_MODEL`; `""` -> agy's own default
  (still "set"); a name `validModel` refuses -> false, nothing changed.
- `pub fn modelsSet() bool` : `/agy model` used, or `AWL_AGY_MODEL` present (even empty), or
  `AWL_AGY_MODELS` has at least one token.
- `pub fn mayRun(m) bool` : true when nothing is set, or `m` equals `defaultModel().name`, or is a token of
  `AWL_AGY_MODELS` (tokens split on `, \t\r\n`). An `AWL_AGY_MODEL` replaced by `/agy model` no longer
  counts.
- `pub fn addAllowed(out: *Buf) void` : `{default or "agy's own default (no model)"}` then `, {x}` for
  each listed model that differs.
- `pub fn defaultModel() struct { name, from }` : session: (`name`, `/agy model`) or (``, `agy's own
  default, by /agy model none`); env non-empty: (`m`, `AWL_AGY_MODEL`); else (``, `agy's own default`).
- `pub fn childEnv(b: []u8) ?[:0]const u8` : `AWL_AGY_MODEL={session_model}` for a background awl; null
  when `/agy model` set nothing.
- `pub fn argv(a: Allocator, prompt, conversation: ?[]const u8, model: ?[]const u8, plan: bool)
  ![*:null]const ?[*:0]const u8` : `error.BadModel` when the call's own non-empty model fails `validModel`
  or `mayRun`. Result:
  `{path} -p {prompt} --output-format json --sandbox --mode {plan|accept-edits}
  [--conversation {c}] [--model {own or default}]`.
  A prompt starting with `-` gets one space prepended. The conversation is **not** validated here
  (tools.zig calls `validConversation`).
- `pub const Result = struct { conversation_id, status, response, @"error": ?Str; num_turns: ?Int(u64);
  usage: ?{ input_tokens, output_tokens, thinking_tokens: ?Int(u64) } }`
- `pub fn parse(a: Allocator, stdout: []const u8) ?Result` : JSON from the start if stdout starts with `{`,
  else from the first `\n{`, to the last `}`; unknown fields ignored; null on any failure.
- `pub fn report(r: ?Result, model, stdout, stderr, code: u32, out: *Buf) bool` : the model-facing text;
  returns whether it is a success. See "Must keep".

### Private helpers
- `skip(fmt, args)` : formats `why_not` (fallback `agy was skipped`).
- `take(p) bool` : `access(p, X_OK)`; real path via `sandbox.resolve`; refuse when it equals
  `readlink("/proc/self/exe")`: `{p} is awl itself (installed as agy): install Antigravity's agy, or set
  AWL_AGY`; refuse when `sandbox.enforce` and the path or its target is `sandbox.writable`: `{p} is where
  the model's commands can write, and agy runs outside the sandbox: install it elsewhere`; otherwise copy
  into `path_b` NUL-terminated.
- `listed()` : tokenizer over `AWL_AGY_MODELS`.
- `sv(?Str)`, `signedOut(s)` (case-insensitive contains any of `authentication required`, `not signed
  in`, `not logged in`, `agy login`).

### Imports used
`sys.getenv`, `sys.z`, `sys.envp` (tests); `sandbox.resolve`, `sandbox.enforce`, `sandbox.writable`;
`Buf`; `jint.Int`, `jint.Str`.

### OS facilities
access(X_OK), readlink `/proc/self/exe`. Env: `AWL_AGY`, `AWL_AGY_MODEL`, `AWL_AGY_MODELS`, `HOME`.
External program: `agy` (flags above; `agy login --status` is run from quota.doctor). Files named in
messages only: `~/.gemini/antigravity-cli/settings.json`.

### Zig techniques
Sentinel-terminated slices and a null-terminated argv allocated from a caller allocator
(`dupeZ`, `allocSentinel`), `std.mem.TokenIterator`, anonymous struct return type,
`parseFromSliceLeaky(.., .allocate = .alloc_if_needed)` (strings may alias `stdout`), `bufPrintZ`.

### Tests (10)
parse + report happy path; report for signed out / quota (exit 3) / failed run; SUCCESS with no answer is
not success; argv shape, plan mode, a `-`-leading prompt, conversation validation; model permission
rules with `AWL_AGY_MODEL` / `AWL_AGY_MODELS` (including an empty list and an empty-but-set model);
flag-like or two-word models refused; `setModel` session rules and `childEnv`; report names the model;
`find` with off / relative / missing / awl itself / `/bin/sh`; `find` skipping a writable agy under `/tmp`
when enforcing.

### Must keep (byte-for-byte; unit tests compare whole strings)
`report` output grammar:
- No parsed result (`r == null`); `said` = trimmed stderr, else trimmed stdout. First line one of:
  - `agy is not signed in. The user runs `agy` once in a terminal and signs in (a Gemini Enterprise seat: Use Business Account); then call again.` (when `signedOut(said)`)
  - `agy reported a quota error: the seat's usage is used up, or not allowed for now (`agy usage` shows it; /agy in awl too).` (exit 3)
  - `agy ran past awl's 30 minutes for a subagent and was stopped; ask for a smaller step, or follow up in its conversation if it named one` (exit 124)
  - `agy could not be started` (exit 127)
  - `agy gave no result`
  then `\nagy said: {first 2000 bytes of said}` when non-empty, then `\n[exit {d}]` when the code is
  neither 0 nor 124. Returns false.
- Parsed result: when status != `SUCCESS`: `agy ended with {status or "no status"}`, `: {error}` if any,
  `\nThe user runs `agy` once in a terminal and signs in; then call again.` when signed out,
  `\nagy stopped at a question it could not ask here; say in the follow-up what to do, or do that step yourself.`
  when status is `WAITING`, then `\n`. Then either the long "ended without an answer" sentence (SUCCESS
  with an empty trimmed response; exact text in the test at line 325) or the response **untrimmed**. Then
  `\n[agy`, ` on {model}` if any, `: {n} turns` if `num_turns`, then usage as
  `{", " if turns else ": "}{in} tokens in, {out + thinking} out`, then
  `; conversation (pass it as conversation for a follow-up): {id}` if any, then `]`.
  Returns `status == SUCCESS and trimmed response non-empty`.
- Example (test): `done: 3 files\n[agy: 2 turns, 120 tokens in, 35 out; conversation (pass it as conversation for a follow-up): c-1]`
- `why_not` messages above and the argv order.

### Blood notes
No fixed-size NUL-terminated buffers needed: `argv` becomes `Vec<str>` (Blood's process API takes
`argv: Vec<str>`, UNVERIFIED), `path` a `str`. A prompt is bytes from the model: validate/convert as the
tools cluster decides.

### Size / risk
~230 lines. Low. Pure string logic plus two syscalls; the sandbox predicates come from another cluster.

---

## 7. quota.zig (936 lines)

### Purpose
`awl quota`, the `/quota` panel, the `quota` tool and `AWL_URL=gcp`. Reads one accounts file
(`~/.config/awl/accounts.json` or `AWL_ACCOUNTS`) describing a Google Cloud project, gets an access token
from the file's `token_cmd`, and queries three Google REST APIs with awl's own HTTP client: BigQuery (the
user's tokens by day and model), Service Usage (per-minute quota limits), Cloud Monitoring (peak minute in
24 h and HTTP 429 counts). Renders a text panel, JSON, a two-line brief, and a "doctor" checklist.

### Globals
| name | role |
|---|---|
| `pub var gcp: ?Gcp = null` | the account, or none |
| `pub var path: []const u8 = ""`, `path_b: [4200]u8` | the accounts file read (or that would be) |
| `pub var why: []const u8 = ""`, `why_b: [700]u8` | why there is no account |
| `cfg_b: [16 << 10]u8` | the file's text; `gcp`'s strings point into it or into `parse_b` |
| `loaded: bool` | `load()` ran |
| `parse_b: [16 << 10]u8` | allocator backing for unescaped config strings (kept alive) |
| `url_b: [600]u8` | the Vertex URL from `vertexUrl()` |
| `tok_b: [8192]u8`, `tok_n`, `tok_at: i64` | the access token and when it was fetched (kept 30 min) |
| `tok_why`, `tok_why_b: [500]u8` | why the token fetch failed |

### Types
```zig
pub const Gcp = struct { project = "", region = "us-east4", location = "global", usage_table = "",
                         user = "", token_cmd = "gcloud auth print-access-token", endpoint = "" };
pub const Window = enum { @"24h", @"7d", @"30d", pub fn hours(w) u32 };   // 24, 168, 720
const Row = struct { key, requests, input, output, total: u64, fn thinking() = total -| (input + output), fn add };
const Quota = struct { kind, model: []const u8, limit: u64, peak: ?u64 = null };
const max_rows = 64;
pub const Report = struct { window = .@"7d", usage: bool, sum: Row, days: [64]Row, n_days, models: [64]Row,
    n_models, quotas: [64]Quota, n_quotas, quota_read: bool, thr: [2]?u64, errs: Buf(64K), strs: Buf(1M),
    reply: Buf(64M), pub fn deinit };
const Svc = enum { bigquery, monitoring, serviceusage };   // @tagName is the host label
const Scratch = struct { b: Buf(64M), fba, fn get() Allocator, fn deinit() };
```

### Public API
- `pub fn load() void` : once. `AWL_ACCOUNTS` non-empty: `off` -> why `AWL_ACCOUNTS=off`; not absolute or
  not `sandbox.plainFile` -> why `AWL_ACCOUNTS must be an absolute path to a file or off, not "{v}"`; else
  read it. Unset/empty: `sys.configPath("awl/accounts.json")`.
- `pub fn setupHint(out: *Buf) void` : `no account: {why}` or
  `no account: write {path or ~/.config/awl/accounts.json} with {"gcp":{"project":"PROJECT"}} (docs/quota.md)`.
- `pub fn vertexUrl() ?[]const u8` : `load()`; host = `endpoint` if set; `global` ->
  `https://aiplatform.googleapis.com`; `us`/`eu` -> `https://aiplatform.{loc}.rep.googleapis.com`; else
  `https://{loc}-aiplatform.googleapis.com`. Side effect: when neither `AWL_KEY` nor `AWL_KEY_CMD` is
  set, `auth.default_cmd = token_cmd`. Returns
  `{host}/v1/projects/{project}/locations/{loc}/endpoints/openapi`.
- `pub fn read(c: Gcp, w: Window, user: []const u8, quotas_only: bool, r: *Report) error{Cancel}!void` :
  usage (unless `quotas_only` or no `usage_table`), quotas (+ peaks), throttles. Each part records its
  own failure line in `r.errs` and the rest still runs.
- `pub fn render(c: Gcp, r: *Report, out: *Buf) void` : the text panel.
- `pub fn brief(out: *Buf) error{Cancel}!void` : for the agy tool's quota error and /agy.
- `pub fn panel(w: Window, out: *Buf) error{Cancel}!bool` : `load`, hint or read + render; true when no
  part failed.
- `pub fn doctor(out: *Buf) error{Cancel}!bool` : step-by-step checks.
- `pub fn main(args: []const [*:0]const u8) u8` : `awl quota [doctor] [--window 24h|7d|30d] [--user EMAIL]
  [--json]`; exit 0, 1 (a part failed), 2 (bad arguments or no account; usage/hint to stderr), 130
  (Ctrl-C). `-h/--help` prints the usage text to stdout, exit 0. `doctor` only as the first argument.
  Before loading it sets `sandbox.paths_only = true`, `sandbox.setup(agent.projectRoot(cwd))` and
  `mcp.hide()`, so "could commands write this file" gets the same answer as in a session.

### Private helpers, by job
**Account file**: `note(fmt, args)`; `readFile()` (missing file: silent; `sandbox.exposed(path)` ->
`{path} not read: the model's commands can write it, and its token_cmd runs outside the sandbox` +
`. Run awl quota in another folder, one that does not hold that file` when `paths_only`; unreadable or
>= 16 KB -> `{path}: cannot read it (or it is over 16 KB)`; parse errors -> `{path}: "gcp" needs
"project"` / `{path}: a project, region, location or usage_table with characters other than letters,
digits, - _ . (usage_table: DATASET.TABLE)` / `{path}: not valid JSON, or a key that is not a string`);
`parse(text)` (validates the whole JSON first; no `gcp` key -> no account and no error; `gcp` must be an
object; each known key must be a string; empty `token_cmd` keeps the default; `endpoint` loses trailing
`/`; names checked by `name()`; `usage_table` must contain exactly one `.`); `name(s, dots)` (1..200
bytes of alphanumerics, `-`, `_`; with `dots` also `.` and one trailing `*`).

**Token**: `token(c) ?[]const u8` : cached 30 minutes; `auth.run(token_cmd, ..)`; first line trimmed;
failure texts `` `{cmd}` failed: {stderr} `` and `` `{cmd}` printed no token ``.

**Requests**: `api(c, svc, method, target, req, body) error{Cancel}!u16` : returns the HTTP status, or 0
with a one-line reason in `body`: the token failure text; `endpoint {base} is not an http:// or https://
URL`; `cannot resolve {name}`; `cannot connect to {name}` + `: {tls.detail}` for TLS failures; `the
request to {name} failed`; `no HTTP reply from {name}`; `the reply from {name} broke off`. Mechanics:
base = `endpoint` or `https://{svc}.googleapis.com`; `parseUrl(base)` then **`u.base = target`** (the full
path and query replace the base; `send` gets path `""`); `http.idle_ms = 30_000` and
`http.api_head = "X-Goog-User-Project: {project}\r\n"` for the duration (both restored); a fresh
connection per request with `keep = false`; body capped at 32 MB; status 401 clears the cached token.
A GET sends one empty body segment.
`failure(what, status, body, out)` : `{what}: ` then the reason (status 0), or `refused by VPC Service
Controls: your organization's perimeter decides this (an access level or an ingress rule for you), not
your IAM role` when the body contains `VPC_SERVICE_CONTROLS` or `vpcServiceControls`, or
`HTTP {status}[: {error.message, first 400 bytes, trimmed}]` plus ` (the token was refused: sign in again,
for example `gcloud auth login`)` for 401 and ` (your account needs read access in the project:
docs/quota.md lists the roles)` for 403 unless the message mentions `quota project`.

**BigQuery**: `usageSql(c, out, hours, dry)` builds the request JSON (exact text below); `readUsage`
(POST `/bigquery/v2/projects/{project}/queries`; `jobComplete` must be the literal `true`; rows are
`rows[].f[].v` strings: day, model, requests, input, output, total; rows with fewer than 6 cells are
skipped; sums into `sum`, `days` (key or `?`) and `models` (key or `unknown`) through `into`; models then
insertion-sorted by total descending, stable); `into` (find by key or append up to 64; keys copied into
`strs`, cut to 120 bytes); `num(s)` (u64 or 0).

**Quotas**: `readQuotas` (GET `/v1beta1/projects/{p}/services/aiplatform.googleapis.com/
consumerQuotaMetrics?view=FULL&pageSize=100[&pageToken=..]`, up to 30 pages; metrics whose name contains
`generate_content`; kind by substring in this order: `input_token` -> `input tokens`, `output_token` ->
`output tokens`, `token` -> `tokens`, `request` -> `requests`, else skipped; limits whose `unit` starts
with `1/min`; buckets whose `dimensions.region` is absent or equals the account's region;
`effectiveLimit` parsed as i64, <= 0 skipped; model = `dimensions.base_model` or `all models`);
`addQuota` (one entry per kind+model, keeping the smallest limit); `readPeaks` (for each of the four
kinds present: a Monitoring query for `token_count` (with `metric.label.type="input"`/`"output"` or none)
or `model_invocation_count`, grouped by `resource.label.model_user_id`, 60 s alignment over 24 h; each
matching quota gets the max point; quotas without traffic get 0, `all models` gets the busiest model's
peak); `tsTarget` (builds `/v3/projects/{p}/timeSeries?filter={pct-encoded}&interval.startTime={stamp}
&interval.endTime={stamp}&aggregation.alignmentPeriod={n}s&aggregation.perSeriesAligner=ALIGN_SUM
&aggregation.crossSeriesReducer=REDUCE_SUM[&aggregation.groupByFields=resource.label.model_user_id]`;
timestamps from `session.stamp(ms, ..)`); `pct` (unreserved `A-Za-z0-9-_.~` kept, others `%XX` uppercase
hex); `timeSeries(c, target, r, ctx, comptime each)` (walks `timeSeries[]`, model label =
`resource.labels.model_user_id`, per series the max and sum of `points[].value.int64Value` (strings),
calls `each(ctx, model, peak, sum)`).

**Throttles**: `readThrottles` : filter `metric.type="serviceruntime.googleapis.com/api/request_count" AND
resource.type="consumed_api" AND resource.label.service="aiplatform.googleapis.com" AND
metric.label.response_code="429"` over 24 h and 7 d (alignment = the whole window), summed across series
into `thr[0]`, `thr[1]`.

**Output**: `tk(n, b)` = `agent.fmtTokens`; `pad(out, s, w, right)` (width in code points); `cols`;
`json(c, r, out)`; `bad()`; `usage_text`.

### Imports used
`sys.getenv`, `configPath`, `exists`, `readFile`, `wallSec`, `setupSignals`, `writeAll`, `stdout`,
`stderr`; `http.parseUrl`, `resolve`, `connect`, `send`, `Response`, `idle_ms`, `api_head`;
`sandbox.plainFile`, `exposed`, `paths_only`, `setup`; `auth.run`, `auth.default_cmd`; `agy.path`,
`agy.find`, `agy.why_not`; `session.stamp`; `Buf`, `bufm.str`; `mcp.J`, `mcp.get`, `mcp.str`, `mcp.hide`;
`tls.detail`; `agent.fmtTokens`, `agent.projectRoot`.

### OS facilities and protocols
getcwd; files `~/.config/awl/accounts.json` / `$XDG_CONFIG_HOME/awl/accounts.json` / `AWL_ACCOUNTS`; env
`AWL_ACCOUNTS`, `AWL_KEY`, `AWL_KEY_CMD`. External programs: the account's `token_cmd` (default `gcloud
auth print-access-token`) and `'{agy.path}' login --status`, both through `auth.run` (`/bin/sh -c`).
HTTPS REST: `bigquery.googleapis.com`, `serviceusage.googleapis.com`, `monitoring.googleapis.com`,
Vertex AI OpenAI endpoint; header `X-Goog-User-Project`.

### Zig techniques
Enum tags that are not identifiers (`@"24h"`), `@tagName` as protocol text (`Svc`, `Window`),
`std.meta.stringToEnum`, `comptime` function parameter + `anytype` context for callbacks (`timeSeries`),
anonymous struct functions as closures, `FixedBufferAllocator` over global buffers whose contents outlive
the call (config strings point into `parse_b`), a 64 MB lazily-touched scratch, `std.json.validate`,
`std.unicode.utf8CountCodepoints`, `std.mem.count`, `std.mem.swap`, multi-line string literals,
`{X:0>2}` formatting, saturating subtraction.

### Tests (3)
1. Accounts file: defaults, endpoint trailing slash, `NoProject`, `BadName` for `p/../x`, an injection
   attempt in `usage_table`, and `a.b.c`.
2. The usage query: `dryRun` is `true`, the query contains ``FROM `p.ds.v` ``, the third parameter's value
   round-trips `a"b`.
3. A Google error: VPC Service Controls named; otherwise `BigQuery: HTTP 404: Not found: Table p:ds.v`.

### Must keep (byte-for-byte)
e2e (lines ~5440-5516, with tests/fake_gcp.py) checks:
- Panel: `Google Cloud: proj-1, us-east4, last 7d`; `throttled (HTTP 429): 3 in 24h, 17 in 7d`; regex
  `input tokens per minute +gemini-3-pro +41.0k of 2.00M +2%` (so the column padding and `fmtTokens`
  output matter); `VPC Service Controls`; `throttled (HTTP 429)`.
- Doctor: lines matching `^ok +token`, `^FAIL +BigQuery.*VPC Service Controls`, `^ok +Service Usage`
  (the step prefix is `ok  ` or `FAIL`, then a space, the step name, `: `).
- JSON (`--json`): object `{"gcp":{"project","region","window","tokens":{requests,input,output,thinking,
  total},"days":[{"day",...}],"models":[{"model",...}],"quotas":[{"kind","model","limit","peak"}],
  "throttled":{"24h","7d"},"errors":[...]}}` followed by a newline; keys appear only when their part was
  read.
- Requests: `Authorization: Bearer tok-gcp`, `X-Goog-User-Project: proj-1`, the BigQuery path, the query
  text containing `` `proj-1.ds.usage` ``, `useLegacySql` false, parameter `hours` = `"168"`, two quota
  pages with `pageToken=page2` and `view=FULL`.
- Exit codes 0/1/2; `accounts.json` in the no-account message; `the model's commands can write it`.
- `AWL_URL=gcp` request path and token.

Panel layout (`render`):
```
Google Cloud: {project}, {region}, last {window}\n
your tokens: set usage_table in the accounts file (a BigQuery view of the project's Vertex AI logs) to see them\n      (no usage_table)
your tokens: {in} in, {out} out, {thinking} thinking; {n} requests\n                                             (usage read)
  {"day" padded to 12}{"requests","in","out","total" each right-aligned in 9}\n      (day table: "thinking" column omitted)
  {"model" padded to 22}{"requests","in","out","thinking","total" each right-aligned in 9}\n
project quota: no per-minute generate-content limits in {region}\n
project quota: peak 1-minute use in the last 24h against the limit in {region}\n
  {kind}{" per minute" padded to 26 - len(kind)}{model padded to 22} {"{peak} of {limit}" right in 16}{"{pct}%" right in 5}\n
  ... or `limit {limit}` when no peak is known
throttled (HTTP 429): {n} in 24h[, {n} in 7d]\n
{error lines}
```
Percent is integer `peak * 100 / limit`.

Brief: `project {project} ({region}):` + ` busiest limit {kind} per minute for {model}, peak {p} of {l}
({pct}%) in the last 24h;` + ` throttled (HTTP 429) {n} times in 24h` + `, {n} in 7d` + ` ({errors})` +
`\n`.

BigQuery request body (exact; `{...}` are substitutions, JSON strings via `bufm.str`):
```
{"useLegacySql":false,"timeoutMs":30000,"parameterMode":"NAMED"[,"dryRun":true],"query":"<SQL>","queryParameters":[{"name":"hours","parameterType":{"type":"INT64"},"parameterValue":{"value":"{hours}"}},{"name":"tz","parameterType":{"type":"STRING"},"parameterValue":{"value":"UTC"}},{"name":"user_email","parameterType":{"type":"STRING"},"parameterValue":{"value":"{user}"}}]}
```
SQL (lines 339-346; newlines are `\n`, two-space indents as shown):
```
SELECT FORMAT_TIMESTAMP('%Y-%m-%d', timestamp, @tz) AS day, COALESCE(labels.model, 'unknown') AS model, COUNT(1) AS requests,
  SUM(COALESCE(SAFE_CAST(jsonpayload_v1_inferenceresponselog.metadata.prompttokencount AS INT64), 0)),
  SUM(COALESCE(SAFE_CAST(jsonpayload_v1_inferenceresponselog.metadata.candidatestokencount AS INT64), 0)),
  SUM(COALESCE(SAFE_CAST(jsonpayload_v1_inferenceresponselog.metadata.totaltokencount AS INT64), 0))
FROM `{project}.{dataset}.{table}`
WHERE (labels.user_id = CONCAT('user:', IF(@user_email = '', SESSION_USER(), @user_email)) OR labels.user_id = IF(@user_email = '', SESSION_USER(), @user_email))
  AND timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL @hours HOUR)
  AND _TABLE_SUFFIX >= FORMAT_DATE('%Y%m%d', DATE(TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL @hours HOUR)))     (only when usage_table ends with *)
GROUP BY day, model ORDER BY day DESC, model
```
Other fixed texts: `BigQuery: a reply that is not the query's rows`, `BigQuery: the query took over 30
seconds; try a shorter --window`, `Service Usage (quota limits): a reply that is not a list of quotas`,
`Cloud Monitoring: a reply that is not a time series`; failure prefixes `BigQuery`, `Service Usage (quota
limits)`, `Cloud Monitoring`; doctor lines `FAIL account: ...`, `ok   account: {path}: project {p},
region {r}`, `` ok   token: `{cmd}` printed one ``, `skip BigQuery: no usage_table in the account file
(your tokens by day and model need one)`, `{p}.{table} can be queried (a dry run)`, `the project's Vertex
AI metrics can be read`, `Vertex AI is enabled in {p} and its quotas can be read`, `Vertex AI
(aiplatform.googleapis.com) is not enabled in {p}`, `skip agy: {why or "Antigravity's agy CLI is not
installed"}`, `{agy.path} is signed in` / `is not signed in: run agy once in a terminal and sign in`. In
doctor a failure's text is `failure("", ..)` with its first two bytes (`: `) dropped. Doctor returns false
right after a token failure (later steps are not printed). The usage text (lines 833-838).

### Blood notes
The J reader maps to `std.json.Cursor` (VERIFIED equivalents in section 12.2). No allocator bookkeeping is
needed: `Scratch`, `parse_b`, `strs` exist only to give slices a home; owned `str`/`Vec` replace them.
`Window` needs a hand-written name table (tags `24h`, `7d`, `30d` are not identifiers). The `timeSeries`
callback becomes a closure argument (Blood closures can be passed as parameters but "can't live in
locals/fields", per SKILL.md).

### Size / risk
~650 lines. Medium: no hard algorithm, but many exact strings, three API dialects, and it sits on top of
tls/http/auth, so it is the best end-to-end check of those (tests/fake_gcp.py speaks plain HTTP through
`endpoint`).

---

## 8. mcp.zig (1643 lines)

### Purpose
Model Context Protocol client over stdio (JSON-RPC 2.0, one message per line). Reads the user's config
(`AWL_MCP` or `~/.config/awl/mcp.json`; never the project's), decides which server programs are safe to
run (they run as the user, outside the sandbox), starts them with a filtered environment and private
cache/tmp folders, performs `initialize` / `tools/list`, exposes tools to the model as `<server>__<tool>`
under a schema-size cap, runs `tools/call`, renders results (text, resources, images), and stops every
server when awl exits. It also hosts the small raw-text JSON reader `J` that quota.zig uses, and the
symlink-replacement defences (`links`, `linksChanged`, `replaceable`) that agent.zig uses for prompt
files.

### Constants
`pub const max_servers = 16`, `max_tools = 512`, `pub const schema_cap = 32 * 1024`, `desc_cap = 2048`,
`result_cap = 48 * 1024`, `watch_cap = 1 << 20`, protocol version `2025-06-18`.

### Globals
| name | role |
|---|---|
| `pub var timeout_ms: u64 = 60_000` | start and per-call limit (AWL_MCP_TIMEOUT) |
| `servers: [16]Server` (uninitialised), `n_servers` | configured servers |
| `tools: [512]Tool`, `n_tools`, `schema_bytes` | offered tools and the bytes their schemas add |
| `pub var pending = false` | servers started, tools not yet listed |
| `pub var off_why: []const u8 = ""` | why MCP is off entirely (also written by main.zig) |
| `config_path` | the config read, for /mcp |
| `tmp_b: [48]u8`, `tmp_sub = "/mcp-tmp"` | this run's temp subfolder name `/mcp-tmp-{pid}-{hex}` |
| `project_ignored: bool` | the project has `.agents/mcp.json` |
| `notes: Buf(64K)`, `notes_shown` | one-line problems, shown once by `ready()` and by /mcp |
| `region: Buf(32M)`, `fba`, `fba_on` | process-lifetime arena (config text, names, argv, schemas) |
| `scratch: Buf(256M)`, `sfba` | per-message parse arena, reset after each |
| `user_b: [4200]u8` | path storage for `hide()` |
| `why_b: [4400]u8` | storage for link-refusal reasons |
| `watch_buf: ?[]u8` | page-allocated 2 MB + 8400 buffer for the watch files |
| `sent_n: usize` | bytes of the last message actually written (partial-send detection) |
| `wb: Buf(64M)` | outgoing request buffer |
| `interrupted: bool` | Ctrl-C during start: remaining servers are not waited for |

### Types
```zig
pub const State = enum { off, starting, ready, failed };
const Server = struct { name, path: [:0]const u8, cwd: [:0]const u8 = "/", argv, env: []const [*:0]const u8,
    pid = 0, to = -1 (its stdin), from = -1 (its stdout), state = .off, why = "", n_tools = 0,
    left = 0 (tools past the cap), id: u32 = 0, used = 0, late = false, rb: Buf(64M), log = "" };
const Tool = struct { server: usize, name, orig, desc, schema: []const u8 };
const Msg = struct { id: []const u8 = "", method: ?[]const u8, result: ?[]const u8, err: ?[]const u8 };
const Err = error{ Cancel, Timeout, Closed, TooBig };
pub const J = struct { sc: std.json.Scanner, a: Allocator,
    pub fn open(a, text, array: bool) ?J;                 // text must be an object (or an array)
    pub fn entry(j) ?struct { k: []const u8, v: []const u8 };   // next key (unescaped) and value as raw text
    pub fn item(j) ?[]const u8 };                         // next array item as raw text
```

### Public API
- `pub fn get(a, obj: ?[]const u8, key) ?[]const u8` : the raw text of `key`'s value in object text `obj`
  (first match); null when `obj` is null, not an object, or broken before the key.
- `pub fn str(a, v: ?[]const u8) ?[]const u8` : a JSON string's text with escapes undone; null for any
  other value.
- `pub noinline fn load(root: []const u8) void` : `sandbox.no_net` -> `off_why = "AWL_NETWORK=off: MCP
  servers use the network as you, so none start"`. Notes `project_ignored`. `AWL_MCP` non-empty: `off` ->
  `off_why = "AWL_MCP=off"`; relative -> note; not a plain file -> note; else read it; in every case the
  user file is not consulted. Otherwise the user path if it exists.
- `pub noinline fn replaceable(p: []const u8) ?[]const u8` : (for agent.zig's prompt files) null unless
  `sandbox.enforce`; `the model's commands can write it` when exposed and not locked; else
  `linksChanged(&.{p})` or `links(p, false, "awl's config folder and its prompt files")`.
- `pub fn hide() void` : `sandbox.hideSecret(0, AWL_MCP file)`, `sandbox.hideSecret(1, user config)`,
  `sandbox.showConfig(dirname(user config))`, `sandbox.lockSettings()`. Runs whether or not servers start.
- `pub fn start() void` : records links on the way to the session folder and config paths (when
  enforcing); if servers exist, refuses all of them when a recorded link changed, a link lies in a
  non-root-owned folder, or the state folder is unsafe (`no server started: {why}`); otherwise `spawn`s
  each `.off` server, marks it `.starting`, sets `pending`, and sends the `initialize` request with a 1 s
  send deadline (errors ignored here).
- `pub fn ready() void` : once per `pending`: if not all servers have written something within 500 ms,
  `ui.note("waiting for MCP servers to start: {names} (up to {n} s; Ctrl-C goes on without them)")`;
  then `hello` for each (one shared deadline), then `list` for each (a new shared deadline). Always: show
  any new notes through `ui.note` (trailing newline trimmed).
- `pub fn tool(name) ?usize` : index of an offered tool; null fast when no tools or the name lacks `__`.
- `pub fn count() usize`.
- `pub fn schema(out: *Buf) void` : for each tool
  `,{"type":"function","function":{"name":"{name}","description":"{escaped desc}","parameters":{schema}}}`.
- `pub fn call(i: usize, args0: []const u8, out: *Buf) error{Cancel}!bool` : runs a tool; result or reason
  into `out`; false on failure.
- `pub fn render(a, name, result: []const u8, out: *Buf) bool` : a `tools/call` result as the model reads
  it; false when `isError`.
- `pub fn stop() void` : close every stdin and SIGTERM every process group first, then `stopOne` each,
  then remove this run's temp folder (when any server was configured).
- `pub fn info(out: *Buf) void` : the `/mcp` text.

### Private helpers, by job
**Arenas**: `arena()`, `scratchAlloc()`, `scratchFree()`, `note(fmt, args)` (appends `mcp: ...\n` to
`notes` and blanks control bytes in the new line via `clean`).

**Config**: `validName` (1..32 of alphanumerics, `-`, `_`); `userPath`; `readFile(path)` (missing: silent;
exposed -> note; read into a 1 MiB arena block; >= 1 MiB -> note); `parse(a, path, text)`; `setup(a, s,
cmd, c) ?[]const u8`; `program(a, cmd, path_env)`; `interpreter(path)`; `usable(p, *skipped)`.
- `parse`: needs an `mcpServers` object. `cwd` for every server = dirname of the **resolved** config path.
  Sets `tmp_sub = "/mcp-tmp-{pid}-{nowNs & 0xffffff in hex}"`. Per entry in config order: `"disabled":
  true` skipped silently; bad name noted; `type` other than `stdio`, or no `command`, noted; a 17th server
  noted; else a `Server` is created and `setup` runs (a returned reason makes it `.failed`, it still
  occupies a slot).
- `setup`: env from the config (<= 256 entries, string values, names non-empty without `=`); the config's
  `PATH` replaces awl's as the search path. PATH entries are kept only if absolute and (when enforcing)
  neither they nor their resolved target are writable by commands. Env order: config variables (minus
  PATH), then `PATH=...`, then the `own_dirs` defaults not set by the config, each as
  `{NAME}={session dir}{sub}` (`/mcp-tmp` becomes `tmp_sub`). Then `program`, `interpreter`, argv =
  program path + `args` (must be an array of strings).
- `program`: a name with `/` must be absolute (`Relative`); else the first `PATH` folder (absolute only)
  holding an executable that is `usable`; `Writable` when the only candidates were writable ones.
- `interpreter`: reads 512 bytes; for `#!` scripts the interpreter (and for `/usr/bin/env`-style lines
  the first path-like argument after `-S`, `-u NAME`, `NAME=value`) must not be writable by commands.

**Symlink watch**: `links(p, record, what)`, `watchFile(i, b)`, `readWatch(w)`, `linksChanged(paths)`,
`stateUnsafe()`. Summary: every path prefix that is a symlink is either *recorded* (`{link}\t{target}\n`
in `{session dir}/mcp-links` and `{XDG_RUNTIME_DIR or /run/user/UID}/awl-mcp-links`, when its parent is
writable by commands this session; stale records whose folder is gone are dropped; files written 0600)
or *refused* when its parent is not owned by root. `linksChanged` refuses when a recorded link on the way
to a path no longer points where it did. `stateUnsafe` requires the session folder and its `mcp-cache` to
be real directories owned by the user and not group/other-writable, sweeps dead runs' temp folders, and
creates this run's temp folder (0700).

**Process**: `openLog(s)` (`{session dir}/mcp-{name}.log`, append, O_NOFOLLOW, 0600, truncated when over
1 MiB, header `--- awl {pid} started {name} ---\n`); `spawn(s)`; `failed(s, why)`; `own(env, k)`;
`envFor(env, buf)`; `stopOne(s) ?u32`; `sweep(dir)`; `rmTree(at, name, depth)`.
- `spawn`: two pipes (O_CLOEXEC), fork. Child: `setsid`, `prctl(PR_SET_PDEATHSIG, SIGTERM)`, exit if the
  parent already changed, dup2 stdin/stdout/stderr (log or `/dev/null`), `sys.unblockAll()`,
  `chdir(cwd)` (failure -> exit 126), `execve(path, argv, envFor(..))`, exit 127. Parent: closes the
  child's ends, sets the write end non-blocking.
- `envFor` runs **in the child**: awl's environment minus `loaders` (exact names, or prefixes when the
  entry ends in `_` or `*`), minus names the config sets, minus (when enforcing, `HOME` excepted) any
  variable one of whose `:`-separated parts (after a leading `@`, with `~/` expanded) is an absolute path
  commands can write or is >= 4000 bytes; then the server's own env.
- `stopOne`: close both pipes, `kill(-pid, SIGTERM)`, poll `wait4(WNOHANG)` every 5 ms for 1 s, then
  SIGKILL group and pid and a blocking wait. Returns the exit code, or `128 + signal`.
- `sweep`: removes `mcp-tmp-{pid}-*` folders (own, real directories) whose pid no longer exists.
  `rmTree`: recursive `unlinkat`, not following links, 16 levels.

**Framing**: `leftMs(deadline)`, `send(s, msg, deadline)`, `send0`, `readLine(s, deadline)`,
`answer(s, id, a, deadline)`, `request(s, method, params, a, deadline)`, `cancelled(s)`.
- `send0`: non-blocking writes; EAGAIN waits with `http.waitFor(s.to, POLLOUT, left)`; EINTR retried;
  other errors `Closed`. `send`: if a message was partly written when it failed, the server is stopped
  (`was stopped: a message to it was cut off (Ctrl-C or a time limit)`).
- `readLine`: compacts the consumed line out of `rb`, scans for `\n` (from where it left off), strips a
  trailing `\r`; a full 64 MB buffer -> `TooBig`; past the deadline one more read is allowed (`late`),
  then `Timeout`; waits with `http.waitFor(s.from, POLLIN, ..)`; EOF -> `Closed`.
- `answer`: loops over lines: non-objects skipped; collects `id` (raw text), `method`, `result` (raw),
  `error` (its `message` string, else raw). A message with a `method` and an id (1..200 bytes) is a
  request from the server: `ping` is answered `{"jsonrpc":"2.0","id":{id},"result":{}}`, anything else
  `{"jsonrpc":"2.0","id":{id},"error":{"code":-32601,"message":"awl does not offer this"}}`;
  notifications are ignored. Returns the message whose raw `id` text equals the decimal request id.
- `request`: `{"jsonrpc":"2.0","id":{n},"method":"{method}","params":{params}}\n`.
- `cancelled`: `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":{n},"reason":
  "stopped by awl"}}\n` with a 200 ms deadline.

**Start-up**: `answered(ms)` (zero-timeout poll of all starting servers every 10 ms); `hello(s,
deadline)` (awaits id 1; then sends, as one write,
`{"jsonrpc":"2.0","method":"notifications/initialized"}\n{"jsonrpc":"2.0","id":2,"method":"tools/list",
"params":{}}\n`); `list(s, si, deadline)` (up to 20 pages; `nextCursor` followed only when 1..500 bytes
without control bytes, `"` or `\`; request `{"jsonrpc":"2.0","id":{n},"method":"tools/list","params":
{"cursor":"{c}"}}\n`); `startFailed(s, e)`; `startFailed2(s, what, msg)` (first failure wins; stops the
server; reason = `what` + `: {msg capped at 200 bytes, redacted}` + ` (exit {code})` + `; its stderr:
{log path}`, control bytes blanked; note `{name} {why}`).

**Tools**: `clean(t)` (bytes < 0x20 and 0x7f -> space; a C1 control encoded as `C2 80..9F` -> two
spaces); `exposed(b, server, orig)` (`{server}__{orig}`, cut to 64 bytes, every byte outside
`[A-Za-z0-9_-]` -> `_`); `addTool` (original name 1..128 bytes; duplicate exposed name noted and dropped;
description cut to 2048 bytes on a character boundary; a schema that does not start with `{` replaced by
`{"type":"object","properties":{}}`; size = `80 + name + desc + schema` + 1 per `"`/`\` + 5 per control
byte in the description; once a server has a tool left out, or 512 tools exist, or the total would pass
32768, the tool and all later ones of that server are counted in `left`); `lookup`.

**Results**: `capped(out, s, room)` (as much as fits, backing off by `redact.edge` so a credential is not
cut in two; returns bytes dropped); `unbase64(dst, src)` (standard alphabet; `=`, `\n`, `\r` skipped; any
other byte -> null); `image(a, name, data, out)`.

### Imports used
`sys.exists`, `getenv`, `configPath`, `homeConfig`, `open`, `close`, `read`, `readFile`, `writeAll`,
`check`, `z`, `nowNs`, `unblockAll`, `envp`; `http.waitFor`; `sandbox.no_net`, `enforce`, `plainFile`,
`exposed`, `lockedHere`, `hideSecret`, `showConfig`, `lockSettings`, `resolve`, `writable`;
`bufm.escape`, `bufm.str`, `Buf`; `redact.on`, `scan`, `edge`; `session.dirPath`, `session.mkdirs`;
`ui.note`; `image.vision`, `image.no_vision`, `image.attach` (errors `NotImage`, `TooLarge`, other);
`build_options.version`.

### OS facilities
pipe2, fork, setsid, prctl(PR_SET_PDEATHSIG), getppid, getpid, getuid, dup2, chdir, execve, exit_group,
fcntl(O_NONBLOCK), write/read on pipes, poll, nanosleep, kill (group and pid, signal 0 probe), wait4
(WNOHANG), open/openat (O_DIRECTORY|O_NOFOLLOW, O_APPEND), lseek, ftruncate, readlink, statx (uid, mode,
type), access(X_OK), mkdirat, unlinkat (+AT_REMOVEDIR), getdents64. Files: `$XDG_CONFIG_HOME/awl/mcp.json`
or `~/.config/awl/mcp.json`, `AWL_MCP`, `{root}/.agents/mcp.json` (existence only), session folder
entries `mcp-links`, `mcp-cache/`, `mcp-tmp-{pid}-{hex}/`, `mcp-{server}.log`,
`{XDG_RUNTIME_DIR}/awl-mcp-links`. Env: `AWL_MCP`, `PATH`, `HOME`, `XDG_RUNTIME_DIR`; set for servers:
the eleven `own_dirs` (`TMPDIR`, `TMP`, `TEMP`, `XDG_CACHE_HOME`, `npm_config_cache`, `UV_CACHE_DIR`,
`GOMODCACHE`, `PUPPETEER_CACHE_DIR`, `CYPRESS_CACHE_FOLDER`, `SE_CACHE_PATH`,
`PLAYWRIGHT_BROWSERS_PATH`); removed: the 36 `loaders` entries (line 632; copy the list verbatim).
External programs: whatever the config names. Wire: MCP over stdio, JSON-RPC 2.0, newline-delimited.

### Zig techniques
- `std.json.Scanner` used as a tokenizer whose `cursor` and `input` fields are read directly to slice
  raw value text (`J.value`: `skipValue`, then trim ` \t\r\n:,` around the span).
- Two bump allocators over lazily-mapped `Buf` regions (process lifetime and per message).
- `[*:null]const ?[*:0]const u8` argv/envp arrays, `concatWithSentinel`, `ArrayListUnmanaged`.
- Code that must be safe between fork and exec (`envFor` uses only stack buffers and pure sandbox
  predicates).
- `getdents64` parsing with `*align(1) linux.dirent64` and `@offsetOf`.
- `for ... else`, labelled `continue :outer`, `inline` switch ranges, `u5` shift counter in `unbase64`,
  `noinline` to keep start-up stack frames small, comptime string concatenation with
  `build_options.version`, `@enumFromInt(0)` for the signal-0 probe.

### Tests (16)
config cwd through a linked config; config shape (url server, bad name, disabled, absolute, missing,
relative; exact notes for bad files); `program` skipping a writable PATH folder; `envFor` loader removal;
note text with escape sequences blanked (exact string); `envFor` dropping variables that name writable
places; `interpreter` cases; `send` cut off vs. nothing written; a refusal that quotes a key is redacted
(also when the 200-byte cut goes through the key); `setup` PATH/own caches/cwd and the 256-variable limit;
framing (log lines, notification, ping answered, foreign request refused, stale id skipped, split
message, error answer, timeout, closed pipe, exact bytes written); tool names, duplicates, schema cap,
`schema()` output; `render` (all part kinds, `isError`, `structuredContent`, empty, size cap, a key cut by
the cap); a real `sh` server end to end (start, list, call, crash with exit 3, not restarted, stop);
`unbase64`; `J`.

### Must keep (byte-for-byte)
Greps in tests/e2e.sh (section 8n, lines 4656-5150) and tests/tui.py, with tests/fake_mcp.py:
- stderr notes: `mcp: hang did not answer in time (AWL_MCP_TIMEOUT)`; `mcp: dead exited while starting
  (exit 1); its stderr: .*mcp-dead.log`; `mcp: fl did not answer in time`; `cfg.json not read: the model's
  commands can write it`; `is a link in a folder of yours`; `\.local was a link to dot/local while
  commands could replace it`.
- Tool results (prefixes compared after `cut`): `MCP server fx did not answer a call in time
  (AWL_MCP_TIMEOUT) and was stopped; its stderr: ... . It is not restarted in this session; do without its
  tools.`; `not run: MCP server fx is not running: did not answer a call in time (AWL_MCP_TIMEOUT) ...`;
  `MCP server fx exited during a call (exit 3); its stderr: `; `not run: MCP server fx is not running:
  exited during a call`.
- `off_why` set by main.zig: `awl -p in a mode other than Full access: nobody can approve a call, so no
  server starts` (tools.zig prints it after `unknown tool: fx__echo`).
- The watch file line format `{link}\t{target}` in `$XDG_RUNTIME_DIR/awl-mcp-links`.
- The server log at `{session dir}/mcp-{name}.log` (tests grep the fake server's stderr there, and that
  it does **not** reach the terminal); the server must not outlive awl; the config's `env` must reach the
  server only; a writable config, a writable program, the project's `.agents/mcp.json`, planted
  `PYTHONPATH`/`NODE_OPTIONS`/`.venv/bin` entries must not run.
- The protocol sequence fake_mcp.py expects: `initialize` (id 1, `protocolVersion` `2025-06-18`,
  `clientInfo.name` `awl`), `notifications/initialized`, `tools/list` (id 2), a `ping` from the server
  answered, `tools/call` with `{"name":..,"arguments":..}` on one line (newlines in the model's arguments
  replaced by spaces).
- `info()` text: `mcp: off ({why})`; `mcp: no servers. Add them to ~/.config/awl/mcp.json as
  {"mcpServers": {"NAME": {"command": …, "args": […]}}} (docs/settings.md)`; `mcp: {config}; each call asks
  in every mode but Full access` then per server `\n  {name}: ` + `{n} tools` / `starting` / `not started`
  / `failed: {why}` + `, {n} left out (the {32} KB schema cap)`; then `\n.agents/mcp.json not read: its
  servers would run the project's code, which the model's commands change`. Note the non-ASCII `…`.
- `render` texts: `the MCP server's result could not be read`; `[resource {uri or ?}]`; `[link {uri or
  ?}]`; `[{type, 40 bytes} content, not shown]`; `\n[… {n} bytes of the result left out …]`; `the tool
  reported an error, with no text`; `(no output)`; image notes `[image, not shown: {image.no_vision}]`,
  `[image, not shown: too large]`, `[image, not shown: not base64]`, `[image, not shown: not PNG, JPEG,
  GIF or WebP]`, `[image, not shown: over 10 MB]`, `[image, not shown: too many images in this step]`,
  `[image attached below]`. Parts are joined by `\n`; the cap is 48 KB of text per result.
- `call` texts: `not run: MCP server {s} is not running: {why}`; `invalid arguments: not a JSON object
  (was the call cut off?)`; `[interrupted by user]`; `MCP error from {s}: {message}`.
- All `note` texts and `setup`/`program` reasons listed above (unit tests compare several exactly).
- Limits: 16 servers, 512 tools, 32 KB schemas, 2 KB descriptions, 64-byte exposed names, 48 KB results,
  64 MB lines, 20 list pages, 256 env variables, 1 MiB config, 1 MiB log before truncation.

### Blood notes (UNVERIFIED unless said)
- `pkg/jsonrpc` exists (client, encode, parse). awl's framing has specific tolerance (non-JSON lines,
  stale ids, server-initiated requests, raw id echo, a deadline shared between servers, partial-write
  detection), so the ~120 lines of `send`/`readLine`/`answer` are better ported directly.
- J/get/str map to `std.json.Cursor` (VERIFIED, section 12.2). One difference to handle: Zig's `J.value`
  returns raw text even for values it never validates deeply beyond token skipping; `Cursor.raw`
  validates the value. Inputs that Zig accepted as "skippable" but Blood rejects would turn into "not
  found"; for well-formed JSON they agree.
- Process start needs: own session (setsid), parent-death signal, chdir, exact argv/env, three redirected
  fds, a non-blocking stdin pipe. `std.sys.process` shows `SPAWN_SETSID`, `actions_dir` (chdir),
  `actions_dup`, env passing and `pipe2`. I found no `PR_SET_PDEATHSIG` in std (a `grep` for `PDEATHSIG`
  under `std/` returned nothing): with posix_spawn it cannot be set in the child without a helper, so
  "servers never outlive awl even when awl is killed" needs FFI `prctl` in a fork path or another
  mechanism. main.zig's `defer mcp.stop()` covers normal exits only.
- With posix_spawn there is no "between fork and exec" code, so `envFor` simply runs in the parent
  (it is pure).
- statx/getdents64/readlink/unlinkat equivalents: `std.sys.Fs` has `list`, `exists`, `make_dir_all`,
  and `remove_all` tests exist; ownership/mode checks (`uid`, `mode & 0o022`) need a stat that exposes
  them (`std.os.BorrowedFd.fstat -> std.sys.CStat` exists; a no-follow lstat was not looked for).

### Size / risk
~1000 lines. High: process control, deadlines and partial writes, the security rules (PATH filtering,
env filtering, symlink watch), and many exact strings.

---

## 9. Dependency-ordered porting sequence

1. **JSON utility** (new, shared): `jget`/`jstr`/array and object walkers over `std.json.Cursor` (replaces
   `mcp.J`, `mcp.get`, `mcp.str`), the lenient integer of `jint.Int`, and `agents.unquote`. Tests: mcp's
   "J" test, jint's tests.
2. **dns** pure functions (`parseIp`, `buildQuery`, `parseAnswer`, `skipName`, `fromHosts`) with the unit
   test; then `query`/`resolve` once the sys cluster offers UDP + a 2 s wait.
3. **netwait** (new, split out of http): `idle_ms`, `connect_ms`, `wait`, `waitFor`. Needs the sys
   cluster's signal fd, tick hook, key fd, event poll, resize fd.
4. **http** part 1: `Url`, `parseUrl`, `resolve`, `waitMs`, `Response` (readHead, body, nextLine,
   reusable) over plain sockets; tests 1-3 (test 2 needs a socketpair or an injectable byte source: design
   `Response` over a small "read some bytes" interface so the every-split test can run in memory).
5. **auth**: `init`, `fresh`, `refreshable` (pure given env), then `run`.
6. **llm** part 1 (no I/O): `Turn`, `Call`, `Small`, `event`, `stuck`, `stuckCall`, `tooLarge`,
   `looping`, `quotaGone`, `hintMs`, `setDetail`, `said`, `parseModels`, `textToolCall` with all 16
   tests. Needs `ui` hooks (stub with `quiet`), `redact`, `fit.addRow`.
7. **http** part 2: `connect`, `send` over plain TCP. **llm** part 2: `open`/`release`/`request`,
   `stream`, `models`, `pickModel`. The plain-HTTP e2e suite (tests/fake_sse.py) becomes runnable here.
8. **agy** (independent of 2-7; needs sandbox predicates).
9. **mcp**: config + `setup`/`program`/`interpreter`/`envFor` (pure given sandbox predicates), tools and
   `render`, then framing, then spawn/stop, then the symlink watch and `stateUnsafe`.
10. **quota** (needs http, auth, agy, the JSON utility, `session.stamp`, `fmtTokens`); testable against
    tests/fake_gcp.py over plain HTTP via `endpoint`.
11. **tls** last: bundle loading, handshake, read/write/flush/pending/epoch, error-name mapping; then the
    https e2e cases (lines 48-66 and 1193-1199).

---

## 10. Cross-module interfaces other clusters need from this one

| consumer | symbols |
|---|---|
| main.zig | `http.parseUrl`, `http.resolve`, `http.idle_ms` (write); `auth.init`, `auth.detail`; `llm.pickModel`, `llm.ModelInfo`, `llm.last_status`, `llm.need_key`, `llm.think_max`, `llm.repeat_on` (write); `quota.load`, `quota.setupHint`, `quota.vertexUrl`, `quota.main`; `agy.find`; `mcp.hide`, `mcp.load`, `mcp.start`, `mcp.stop`, `mcp.timeout_ms` (write), `mcp.off_why` (write); `tls.detail`; error tags `BadUrl`, `Resolve`, `Connect`, `Closed`, `Timeout`, `Tls`, `Status` |
| agent.zig | `llm.Cfg`, `llm.Turn`, `llm.Call`, `llm.TextCall`, `llm.Error` (incl. `Budget`, which agent raises), `llm.stream`, `llm.textToolCall`, `llm.said`, `llm.detail`, `llm.detail_len`, `llm.last_status`, `llm.retry_ms`, `llm.spent`, `llm.template_err`, `llm.err_event`, `llm.lasting`, `llm.need_key`, `llm.think_max`, `llm.max_calls`, `llm.max_id`; `http.idle_ms` (read/write), `http.wait`; `auth.fresh`, `auth.refreshable`, `auth.google`, `auth.detail`; `mcp.ready`, `mcp.count`, `mcp.schema`, `mcp.replaceable`; `tls.detail` |
| tools.zig | `http.parseUrl`, `resolve`, `connect`, `send`, `Response` (incl. `html`, `location_b/location_n`, `status`), `waitFor`, `idle_ms`; `tls.detail`; `agy.path`, `why_not`, `argv`, `parse`, `report`, `mayRun`, `modelsSet`, `addAllowed`, `defaultModel`, `setModel`, `validModel`, `validConversation`, `max_prompt`, `timed_out`; `quota.gcp`, `quota.brief`, `quota.panel`, `quota.Window`; `mcp.tool`, `mcp.call`, `mcp.load`, `mcp.off_why` |
| tui.zig | `http.wait`; `llm.models`, `llm.ModelInfo`; `quota.Window`, `quota.panel`, `quota.doctor`; `mcp.info`, `mcp.ready` |
| agents.zig | `agy.setModel`, `agy.childEnv` |
| sandbox.zig | only file names (`mcp.json`, `auth.json`) in its own rules; no symbol |

Interfaces this cluster needs from others: listed in 0.2. The ones that shape the design most: the sys
poll hooks used by `waitFor`; `sandbox.writable/resolve/exposed/enforce`; `session.dirPath`; `ui.reasoning`
/ `ui.content` / `ui.forming` / `ui.note` (streaming callbacks invoked from inside `llm.event` and
`mcp.ready`).

---

## 11. The hardest 10 pieces

1. **TLS (tls.zig)**: replacing `std.crypto.tls` with `pkg/tls` (TLS 1.3 only, pre-alpha), driven from
   awl's poll loop with Ctrl-C and idle timeout, PEM bundle with per-certificate tolerance, the literal
   `TlsCertificateNotVerified`, `pending()` and `epoch` for keep-alive.
2. **`http.waitFor`**: one poll loop for the target fd, SIGINT, keys, UI events, resize and UI ticks, with
   round-up deadlines and settle timing; every blocking wait in awl depends on it, and it must map onto
   Blood's poller or a raw poll binding.
3. **`http.Response` framing**: chunked/length/close bodies and line splitting that give identical output
   for every split point of the wire (test 2), plus `reusable` for keep-alive.
4. **`llm.event` tool-call assembly**: index-less deltas, late/empty/repeated ids, sparse indexes, 16-call
   overflow, 1 MB id/name limit, Gemini signatures, token clamping, first/last-token timing, with
   Zig-std.json-compatible strictness (invalid UTF-8 refused, surrogates decoded, lenient integers).
5. **`llm.looping` / `stuck` / `stuckCall`**: exact periodicity detection with pinned thresholds and
   outputs (block length, start offset, kept text, detection latency).
6. **`llm.textToolCall`**: six textual tool-call dialects with ~100 pinned cases and no out-of-bounds on
   hostile input (Blood traps on a bad index where Zig's tests rely on checked slicing never firing).
7. **MCP process control**: spawn with setsid, parent-death signal, chdir, filtered env, log redirection,
   non-blocking stdin; deadline-bound line I/O with partial-write detection; group kill and reaping.
8. **MCP trust rules**: PATH and env filtering, `#!` interpreter check, config exposure, the symlink watch
   files and `stateUnsafe`; all security-relevant, all with e2e coverage.
9. **`auth.run`**: a shell command run as the user with capped dual-stream capture, 60 s limit, Ctrl-C
   through the signal fd, and process-group kill.
10. **Connection reuse in llm** (`open`/`release`/`request`): the reuse predicate, the single silent
    retry on a stale kept connection, shutdown before close, the 250 ms post-`[DONE]` drain, and the
    BOOTTIME idle limit.

Runner-up: quota's exact output and three API dialects (long, but not hard).

---

## 12. Blood notes and probes

Toolchain: `blood` from `~/.blood/bin`, projects under
`/tmp/claude-0/s/888852506525/scratchpad/probes/awl-net/` (`p/` and `g/`).

### 12.1 VERIFIED compiler facts hit while probing

- A mutable top-level value is refused:
  `rejected syntax_error: a top-level value is a `const`: `const NAME: u64 = 1``. Every Zig file-level
  `var` in this cluster needs a home in a struct or a stateful layer.
- `assert_eq(...)` unqualified is unbound in a test:
  `rejected unbound_name: assert_eq is not bound; did you mean std.test.assert_eq or
  std.testing.assert_eq?`. Plain `assert a == b` works.
- `??` binds looser than `==`: `assert f(x) ?? "" == "y"` fails with
  `rejected type_mismatch: expected `str`, found `bool``; write `assert (f(x) ?? "") == "y"`.
- A test whose title equals a function's name is a duplicate:
  `rejected duplicate_definition: `g.wait_ms` is declared in g.blood and g_tests.blood` for
  `test "wait_ms"` next to `fn wait_ms`. Zig test names such as "parseUrl" must be reworded.
- Byte/char literals compare with `u8` (`v[0] != '"'`, `c == '.'`, `c - '0'`), and `.to_u64()` widens.

### 12.2 VERIFIED: the J reader's `get` and `str` over std.json.Cursor

`p/jx.blood` (compiles; test below passes with `blood test jx_tests.blood`:
`ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0`):

```blood
namespace p

/// Raw text of `key`'s value in object text `obj`, or None (mcp.zig `get`).
pub fn jget(obj: [u8], key: str) -> Option<[u8]> {
    try {
        let c = std.json.Cursor.new(obj)
        match c.get_field(key)? {
            .Some(v) => .Some(v.raw()?)
            .None => .None
        }
    } catch { std.json.Bad { .. } => .None }
}

/// A JSON string's text with escapes undone; None for any other value (mcp.zig `str`).
pub fn jstr(v: [u8]) -> Option<str> {
    if v.len() == 0 || v[0] != '"' { return .None }
    try { .Some(std.json.Cursor.new(v).as_str()?) } catch { std.json.Bad { .. } => .None }
}
```

`p/jx_tests.blood` (the cases of mcp.zig's "J" test):

```blood
namespace p

test "jget raw text and jstr" {
    let o = std.bytes.of_str(" {\"s\": {\"t\":[1, 2]} , \"b\":\"x\\\"y\", \"n\":-3.5,\"id\":5}")
    let s = jget(o, "s")
    assert s.is_some()
    if s is .Some(v) { assert (std.text.from_utf8_slice(v) ?? "") == "{\"t\":[1, 2]}" }
    if jget(o, "n") is .Some(v) { assert (std.text.from_utf8_slice(v) ?? "") == "-3.5" }
    if jget(o, "b") is .Some(v) { assert (jstr(v) ?? "?") == "x\"y" }
    assert jget(o, "none").is_none()
    assert jget(std.bytes.of_str("[1]"), "s").is_none()
    assert jget(std.bytes.of_str("{\"s\":"), "s").is_none()
    // items of a list
    let l = std.bytes.of_str("[ \"a\" ,{\"k\":[]}, 3 ]")
    let c = std.json.Cursor.new(l)
    let got: Vec<str> = []
    try {
        while c.next_elem()? is .Some(e) { got.push(std.text.from_utf8_slice(e.raw()?) ?? "") }
    } catch { std.json.Bad { .. } => {} }
    assert got.len() == 3
    assert got[1] == "{\"k\":[]}"
}
```

Confirmed by this test: `Cursor.raw()` returns the value's exact source text without surrounding
whitespace (`{"t":[1, 2]}`, `-3.5`); `get_field` on a non-object or truncated object fails `std.json.Bad`
(mapped to None); `next_elem` iterates array items; `as_str` undoes `\"`.
Not checked: object iteration with `next_field` (`std.json.Field { key_raw: [u8], value: Cursor }`,
`Field.key_str()` exist in source), behaviour on duplicate keys (Zig's `get` returns the first), on
invalid UTF-8 or lone surrogates inside strings, and on NUL escapes.

### 12.3 VERIFIED: `http.Response.waitMs`

`g/g.blood` (test "retry-after values" passes: 30 -> 30000, 1.5 -> 1500, 0 -> 0, `.5`/`-5`/empty -> None,
a 23-digit number -> 1099511627776):

```blood
namespace g

/// Saturating helpers the port needs (Zig -| +| *|).
pub fn sat_sub(a: u64, b: u64) -> u64 { if a > b { a - b } else { 0 } }

/// http.zig Response.waitMs: "30", "1.5" in `unit` ms; None for anything else.
pub fn wait_ms(v: [u8], unit: u64) -> Option<u64> {
    if v.len() == 0 { return .None }
    let ms: u64 = 0
    let scale: u64 = unit
    let point = false
    let cap: u64 = 1099511627776
    for i in 0..v.len() {
        let c = v[i]
        if c == '.' && !point && i > 0 {
            point = true
            continue
        }
        if c < '0' || c > '9' { return .None }
        let d: u64 = (c - '0').to_u64()
        if point {
            scale = scale / 10
            ms += d * scale
        } else {
            ms = if ms >= cap { cap } else { std.num.min(ms * 10 + d * unit, cap) }
        }
    }
    .Some(ms)
}
```
Note: this version is safe for `unit <= 3_600_000` (the largest awl passes); Zig's saturating form is safe
for any unit.

### 12.4 UNVERIFIED observations from Blood's source (signatures as printed by `blood map --sig` or grep)

- `std.sys.Net` service: `socket(family, kind) -> std.os.Fd`, `connect(addr, timeout: Option<Timespec>)`,
  `connect_start(addr) -> std.os.TcpConnectStart`, `connect_finish(fd)`, `set_nonblocking(fd, on)`,
  `send(fd, bytes: [u8])`, `send_from`, `recv_upto(fd, mut into: Bytes, max_bytes) -> u64`,
  `Net.recv(fd, mut into) -> u64`, `readable(fd) -> u64`, `shutdown_write(fd)`, `send_to(fd, addr,
  bytes)`, `recv_from(fd, mut into, max) -> DatagramInfo`, `close(move fd)`, `Net.close_quiet`;
  `std.sys.dial_udp(addr)`, `bind_udp(addr)`. All `fails { std.sys.IoError }`.
- `std.sys.Poll` service: `open() -> Poller`, `register(mut p, fd: i32, token, interest)`, `modify`,
  `deregister`, `wait(mut p, mut out: Vec<PollEvent>, timeout_ns: Option<u64>) -> u64`, `close`;
  `Poller.was_interrupted()`.
- `std.sys.Dns.resolve(host: str) -> Vec<str> fails { std.sys.DnsError }`.
- `std.sys.TlsRoots.system_roots() -> std.sys.RootSource`; `tls.TrustStore.from_pem(pem: [u8])`,
  `.system()`, `.from_source(src)`, `.insert_der(mut t, der)`, `.len()`, `.skipped()`.
- `pkg/tls/io`: `Handshake.client(move cfg: tls.ClientConfig, move fd, seed: [u8; 32], now:
  std.time.Timestamp, now_ms, timeout_ms)`, `Handshake.client_manual(move cfg, move fd, seed, now)`,
  `Handshake.drive(move state, now_ms) -> Drive fails { HandshakeError }` (`HandshakeError { Timeout, Io,
  Protocol }`), `Handshake.advance(move state) -> Drive fails { tls.Error }`, `Stream.read(move s, mut
  plain) -> (Stream, Flow)`, `Stream.write(move s, plain)`, `Stream.flush(mut s) -> Flush`,
  `Stream.buffered_read(s) -> u64`, `Stream.peer_closed(s)`.
- `std.sys.process`: posix_spawn-based (`spawn_attrs(.., argv: Vec<str>, envp: Vec<str>)`), `pipe2`,
  `kill(pid, sig)`, `waitid`, `Process.run(cmd: std.sys.Command) -> std.sys.Output fails { IoError,
  Nonzero }`, `run_status`, `Process.self_path()`, `Process.pid()`; setsid via a spawn flag
  (`std.sys.SPAWN_SETSID`).
- Blood std binds libc functions by name (`= "waitpid"`, `= "posix_spawnp"`, ...): awl's "static, no
  libc" property is not preserved by std's process/fd layers. That is a whole-project question, not
  specific to this cluster.
- `std.json`: `Cursor` (above), `Value.parse(text)`, `Doc.parse`, `Framer` (incremental value framing),
  `decode<T: std.Json>`; `pkg/http`: `http.SseParser`, `ChunkedDecoder`; `pkg/jsonrpc`.
