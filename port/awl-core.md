# awl-core porting specification

Scope: `/home/user/awl/src/` files main.zig sys.zig buf.zig lex.zig jint.zig wrap.zig fit.zig summary.zig
owl.zig ledger.zig plan.zig prompts.zig skills.zig reads.zig selcopy.zig look.zig image.zig redact.zig
(6124 lines, 79 `test` blocks). Every file was read whole. Line numbers refer to the Zig source.

Status of Blood statements in this file: **I compiled no Blood for this task** (the task did not ask for
it). Every Blood name, signature or idea below is taken from `skills/blood/SKILL.md`,
`skills/blood/references/{language,traps}.md` or a `grep` of `/home/user/anomalyco/blood/std`, and is
marked **UNVERIFIED** unless it is a plain quotation of those docs. Zig facts are verified by reading.

Conventions used below:
- "byte-exact" = a shell/python suite or a unit test compares these bytes; a port must emit the same.
- `Buf` = awl's mmap-backed byte buffer (buf.zig). `[]const u8` is a borrowed byte slice (NOT guaranteed
  UTF-8 anywhere in awl: file contents, model output, terminal input all pass through as raw bytes).
- Blood has no `usize`; use `u64`. Blood `str` is UTF-8 and slicing it traps off a char boundary
  (language.md "Text and bytes"), so **all awl text must be handled as `[u8]` / `std.bytes.Bytes` /
  `Vec<u8>`, never `str`**, except for literals and proven-ASCII output. This is the single most
  pervasive design decision for the port.

---------------------------------------------------------------------------------------------------

## 0. Global facts that shape every module

1. **Process model.** One thread, no libc, raw Linux syscalls through `std.os.linux`. All state is
   file-level `var` (module globals); there is no allocator in these 18 files except
   `std.heap.page_allocator` in summary.zig (one `std.json.parseFromSlice`), a caller-supplied
   `std.mem.Allocator` in plan.zig/reads.zig (callers pass a `FixedBufferAllocator` over a `Buf`), and
   test allocators. Memory is: stack arrays, `.bss` arrays, and `Buf` regions.
   Blood: module-level mutable globals are not described in SKILL.md/language.md (only `const`). How to
   hold program-wide mutable state (a state struct threaded by `mut`, a stateful `layer`, or
   `std.sync.Atomic`/`std.cell`) is a cross-cluster decision. UNVERIFIED which works. This file lists
   every global so a `State` struct per module can be built mechanically.
2. **Returned slices into static storage.** Many functions return a slice of a static ring buffer
   (`fit.row`: 4 slots; `look.on`: 16 slots; `look.chip`: 1 slot; `skills.notes`; `summary.lastError`;
   `plan.parse` .bad). In Blood return an owned `Vec<u8>`/`str` instead; ring semantics need not be kept
   (they exist only to avoid allocation). Callers rely only on "valid for the next few calls".
3. **Function-pointer hooks** (set by other modules, called from sys.zig waits): `sys.tick`, `sys.event`,
   `sys.settle`, `sys.on_quit`, `sys.resized`; main sets `session.on_start`, `session.on_lost`,
   `tools.ask`, `agent.steer`; `wrap.Wrap.out` is a `*const fn([]const u8) void`. Blood closures are
   second-class and cannot be stored in a field or local (language.md "Closures"); `fn(A) -> B` function
   pointer types exist ("`fn(A) -> B` is a function pointer") but storing one in a global is UNVERIFIED.
   Fallback: an enum tag + a central `match` dispatcher (e.g. `enum TickHook { None, Tui }`).
4. **Import cycles** (Zig allows them; Blood has no imports, only namespaces, so cycles between
   namespaces of one package are presumably fine — UNVERIFIED; if packages are split, these cycles force
   the listed modules into ONE package):
   - `fit -> screen.cells`, `fit -> ui.invisible` (lazy `@import("ui.zig")` inside the function), while
     `ui -> fit`, `screen -> wrap`, `wrap -> screen.cells`. Essential direction: fit/wrap need two pure
     functions (`screen.cells(bytes) usize`, `ui.invisible(cp) bool`). Break the cycle by moving those
     two pure functions into a leaf module (suggest namespace `awl.width`); they are quoted in §fit.
   - `skills <-> prompts` (prompts uses skills.find/all/cut/clean/project_trusted; skills does not
     import prompts — one-directional, fine). `skills -> sandbox.userHidden/showSkill`,
     `prompts -> sandbox.userHidden`.
   - `summary <- plan (Ran type only)`, `summary <- ui.err (noteError)`, `summary <- tools, agent, main`.
   - `reads -> session.view_path` (data only), tests of reads -> tools/undo.
   - `selcopy <-> agents` (selcopy uses agents.focus/setFocus/Focus; agents imports selcopy).
   - `owl -> ui` (plain/muted/accent/fg/raw/color), `ledger -> look, fit`, `look -> sys` only.
   - `image -> sandbox.execIn/envp`, `image -> buf.str`.
   - `main -> everything`.
5. **Zig std pieces relied on, with exact functions** (collected over the 18 files):
   - `std.mem`: eql, indexOf, indexOfPos, indexOfScalar, indexOfScalarPos, indexOfAny, indexOfAnyPos,
     lastIndexOf, lastIndexOfScalar, startsWith, endsWith, trim, trimEnd, count, span, sliceTo,
     splitScalar, tokenizeAny, copyForwards, copyBackwards, reverse (test), alignForward, asBytes.
   - `std.fmt`: bufPrint, bufPrintZ, parseInt (base 10 and 16), allocPrint (tests). Format specs used:
     `{s}`, `{d}`, `{d:0>2}`, `{d: >4}`(test), `{x}`, `{x:0>4}`, `{{`/`}}`.
     **parseInt(T, s, 10) semantics to keep:** optional leading `+` or `-`; `_` allowed between digits
     (`"1_000"` = 1000); empty string, lone sign, leading/trailing `_`, any other byte -> error; overflow
     of T -> error. So `AWL_MAX_STEPS=+5` and `=1_0` are accepted today. Blood `std.num.parse_u64(str)
     -> u64 fails { Malformed, std.Overflow }` (SKILL.md) — whether it takes `+`/`_` is UNVERIFIED;
     write an own `parse_uint(bytes, max) -> Option<u64>` to be exact (15 lines).
   - `std.ascii`: isDigit, isAlphabetic, isAlphanumeric, isUpper, isLower, toLower, lowerString,
     indexOfIgnoreCase.
   - `std.unicode`: utf8ByteSequenceLength (first byte -> 1..4 or error for 0x80..0xBF and 0xF8..0xFF),
     utf8Decode (strict: rejects overlong, surrogates D800..DFFF, > 10FFFF, bad continuation bytes).
   - `std.json`: parseFromSlice, parseFromSliceLeaky, innerParse, Scanner (nextAlloc, nextAllocMax,
     peekNextTokenType, next), ParseOptions{ignore_unknown_fields, allocate, max_value_len}, validate
     (test). Custom `jsonParse` hooks (jint, plan).
   - `std.hash.Wyhash` (seed 0; init/update/final and one-shot hash) — in-memory only, never persisted.
   - `std.base64.standard.Encoder` (calcSize, encode) — standard alphabet with `=` padding.
   - `std.Io.Writer.fixed` (bounded formatting into a slice), `std.heap.page_size_max`,
     `std.heap.pageSize()`, `std.fs.path` (basename, dirname, extension), `std.meta.stringToEnum`,
     `std.enums.values` (tests), `std.math.maxInt`, `std.time.ns_per_s/ns_per_ms`, `std.Random` (test).
6. **Blood facilities that look relevant (all UNVERIFIED, found by grep only):**
   `std.enc.base64_encoded_len(len, alphabet)`, `std.enc.base64_encode_into(bytes, alphabet, mut out)
   -> u64`, `std.enc.push_base64` (std/enc/base64.blood:355-447); `std.hash.Xxh64.new(seed)/update/
   finish` (std/hash.blood:2213-2264) and a wyhash in std/hash_fast.blood; `std.text.char_width`,
   `std.text.str_width` (std/unicode.blood:161-188; awl must NOT use these — it has its own width table
   that tests pin); `std.json.Cursor` (allocation-free walker: `.field(k)?`, `.next_elem()?`,
   `as_str()`, `as_str_raw()`, `as_u64()`); `std.sys.Process` (`run_status`, `pid() -> u32`,
   `kill(pid, sig)`, `exit(code: u8)`), `std.sys.Signals`, `std.sys.Poll`, `std.sys.Tty`, `std.sys.Env.var`,
   `std.sys.Fs` (read/write/list/exists/open/close/`write_atomic`), `std.sys.Clock.now() -> u64`,
   `std.sys.Clock.wall()`. Blood's runtime links libc and needs Clang (SKILL.md "A project"); **awl's
   "static, no libc" property cannot be kept as-is** — every raw syscall below becomes either a
   `std.sys.*` call or an `extern service` libc binding (`blood guide ffi`; shape seen in
   std/os.blood:306 `fn poll(mut fds: std.os.PollBatch, nfds: std.ffi.CNfds, timeout_ms: i32) -> i32
   fails { std.os.Errno } = "poll";`).

---------------------------------------------------------------------------------------------------

## 1. sys.zig (357 lines) — syscall layer, env, hooks, signals

**Purpose.** Thin wrappers over raw Linux syscalls with an awl error set, the process environment,
XDG config paths, a "system tool" finder that never consults PATH, and the wait-loop hooks (tick,
event fd, settle, key fd, signalfd-based SIGINT/quit/WINCH). Imported by 29 of the 39 source files; the
most used symbols repo-wide are close(246), z(175), nowNs(170), writeAll(131), envp(122), getenv(105),
open(100), readFile(68), check(62), read(59), exists(55).

**Compile-time guard.** `comptime { if os != .linux @compileError("awl is Linux only: ...") }`.

**Globals.**
| name | type / init | role |
|---|---|---|
| `last_errno` (pub) | `linux.E = .SUCCESS` | errno of the last failed `check`; only reader: tools.zig:2030 prints `@tagName` (e.g. "NOSPC") |
| `envp` (pub) | `[]const [*:0]const u8 = &.{}` | the environment block, set once in main; tests swap it |
| `tick` (pub) | `?*const fn () void = null` | TUI hook run about every 200 ms from waits |
| `tick_ms` (pub const) | 200 | |
| `last_tick` | u64 = 0 | monotonic ns of last tick |
| `in_tick` | bool | re-entrancy guard |
| `event_fd` (pub) | fd_t = -1 | extra fd waits poll (selcopy) |
| `event` (pub) | `?*const fn () bool` | called when event_fd readable; false = keys must be read first |
| `in_event` | bool | guard |
| `settle` (pub) | `?*const fn () void` | deferred-output hook |
| `settle_at` (pub) | u64 = 0 | monotonic ns when settle is due; 0 = none |
| `key_fd` (pub) | fd_t = -1 | terminal fd polled while tick hook is set |
| `sigfd` (pub) | fd_t = -1 | signalfd for SIGINT (later also TERM/QUIT/HUP) |
| `on_quit` (pub) | `?*const fn () void` | run before exit on TERM/QUIT/HUP |
| `winch_fd` (pub) | fd_t = -1 | signalfd for SIGWINCH |
| `resized` (pub) | `?*const fn () void` | |

**Public API (Zig signature — contract).**
- `pub const fd_t = i32; stdin=0, stdout=1, stderr=2`.
- `pub const Error = error{ Sys, Interrupted, NotFound, Exists, Access, Timeout };` (Timeout is never
  produced here; other modules use it.)
- `pub fn check(rc: usize) Error!usize` — raw syscall return to value/error; stores `last_errno`.
  Mapping: EINTR->Interrupted, ENOENT->NotFound, EEXIST->Exists, EACCES|EPERM->Access, else Sys.
- `pub fn show(terminal: fd_t, bytes: []const u8) void` — writeAll ignoring errors.
- `pub fn writeAll(fd, bytes) Error!void` — loops over short writes, retries EINTR.
- `pub fn read(fd, buf: []u8) Error!usize` — one read, retries EINTR; 0 = EOF.
- `pub fn quickAck(fd) void` — `setsockopt(fd, IPPROTO_TCP, TCP_QUICKACK, 1)`; callers set it before
  each read (the kernel clears it).
- `pub fn close(fd) void`.
- `pub fn z(buf: []u8, s: []const u8) [:0]const u8` — NUL-terminate `s` into `buf` (truncates to
  buf.len-1); if `s.ptr == buf.ptr` terminates in place. Pure Zig-ism; in Blood whatever the FFI/`std.sys`
  path type is (`std.path.OsPath.from_str`, UNVERIFIED) replaces it.
- `pub fn open(path: []const u8, flags: linux.O, mode: linux.mode_t) Error!fd_t` — `openat(AT_FDCWD)`,
  path limited to 4095 bytes (silently truncated by `z`).
- `pub fn exit(code: u8) noreturn` — `exit_group`. **No defers/atexit run**; callers restore the
  terminal first.
- `pub fn nowNs() u64` — CLOCK_MONOTONIC in ns. `pub fn wallSec() i64`, `pub fn wallMs() i64` —
  CLOCK_REALTIME.
- `pub fn isatty(fd) bool` — true iff `ioctl(fd, TIOCGWINSZ)` succeeds (NOT `isatty(3)`/TCGETS).
- `pub fn termRows() u16` / `termCols() u16` — TIOCGWINSZ on **stdout**; 24 / 80 when it fails or is 0.
- `pub fn getenv(name) ?[]const u8` — linear scan of `envp`; **an empty value is returned as ""
  (non-null)**; first match wins.
- `pub fn configPath(buf, sub) []const u8` — `$XDG_CONFIG_HOME/sub` when XDG_CONFIG_HOME is non-empty
  AND starts with `/`; else `homeConfig`. `pub fn homeConfig(buf, sub)` — `$HOME/.config/sub` when HOME
  starts with `/`, else `""`. Overflowing `buf` gives `""`.
- `pub fn childEnvp(src, buf: []?[*:0]const u8) [*:null]const ?[*:0]const u8` — copies every entry
  whose text does not start with `AWL_` (prefix test on the whole `NAME=value` string, so `X=AWL_Y`
  stays); entries beyond buf.len-1 are dropped; NULL terminated.
- `pub fn systemTool(name, buf) ?[:0]const u8` — first of `$AWL_TOOL_DIR`, `/usr/local/bin`, `/usr/bin`,
  `/bin` (a dir that is empty or not absolute is skipped) where `access(path, X_OK)` succeeds. Never PATH.
- `pub fn readFile(path, buf: []u8) Error![]u8` — open O_CLOEXEC, read until buf full or EOF; **silently
  truncates** at buf.len.
- `pub fn exists(path) bool` — `faccessat(AT_FDCWD, path, F_OK, 0)`.
- `pub fn peakRssKb() u64` / `rssKb() u64` — the number after `VmHWM:` / `VmRSS:` in
  `/proc/self/status` (first 2048 bytes), 0 on any failure.
- `pub fn maybeTick() void` — runs `tick` if set, not re-entered, and >= 200 ms since last (wrapping
  subtraction `now -% last_tick`).
- `pub fn runEvent() bool` — runs `event` (true when none or re-entered).
- `pub fn eventPoll() linux.pollfd` — `{fd = event_fd if event set and not in_event else -1, POLLIN}`.
- `pub fn settleDue() void` — if `settle_at != 0 and nowNs() >= settle_at` call `settle` (the hook
  itself must zero `settle_at`; main.slowServer does).
- `pub fn settleMs(ms: i32) i32` — ms until settle due (+1, capped at maxInt(i31)), min with `ms`
  unless `ms < 0`.
- `pub fn keyTick() void` — run tick now (not re-entered), reset `last_tick`.
- `pub fn setupSignals() void` — block SIGINT and SIGPIPE (`sigprocmask(SIG_BLOCK)`), create
  `signalfd(-1, {INT}, SFD_NONBLOCK|SFD_CLOEXEC)` into `sigfd`.
- `pub fn catchQuit(f) void` — widen the same signalfd to {INT, TERM, QUIT, HUP}; only if that succeeds
  set `on_quit` and block those signals (order matters: fd first, then block).
- `pub fn watchResize(f) void` — signalfd for WINCH into `winch_fd`, then block WINCH.
- `pub fn drainResize() void` — read winch_fd until it fails, then call `resized`.
- `pub fn drainSignals() void` — read up to 4 `signalfd_siginfo` (128 bytes each) at a time; any
  signal that is not SIGINT: call `on_quit`, `exit(128 + (signo & 63))`. SIGINTs are just consumed
  (callers treat "sigfd readable" as Ctrl-C).
- `pub fn unblockAll() void` — `sigprocmask(SIG_SETMASK, empty)`; called in forked children before exec.

**Private helpers.** `join(buf,a,b,c)` (bufPrint or ""), `procStatus(key)`.

**Imports.** `std` only (`std.os.linux`, `std.posix.winsize`, `std.fmt`, `std.mem`).

**Syscalls.** write, read, close, openat, exit_group, clock_gettime(MONOTONIC, REALTIME), ioctl
TIOCGWINSZ, setsockopt TCP_QUICKACK, access, faccessat, sigprocmask, signalfd (signalfd4), and
(through callers) poll. Files: `/proc/self/status`. Env: `XDG_CONFIG_HOME`, `HOME`, `AWL_TOOL_DIR`.

**Zig techniques.** Sentinel slices `[:0]const u8`, `[*:0]const u8`, `[*:null]const ?[*:0]const u8`
(argv/envp shapes for execve); packed `linux.O` flag structs; `@ptrCast(&info)` to read a struct from
an fd; function-pointer globals; `-%` wrapping and `-|` saturating arithmetic (Blood traps on overflow
by default: use `wrapping_sub` / an explicit `if a > b { a - b } else { 0 }`).

**Tests (3).** configPath table (relative/empty XDG ignored; HOME relative -> ""); systemTool finds
`/usr/bin/env` with a bogus PATH and AWL_TOOL_DIR and returns null for a missing tool; childEnvp
drops `AWL_*` only.

**Byte-exact / behaviour to keep.**
- Signals arrive through a **signalfd that is polled**, not through handlers; SIGPIPE is blocked (a
  write to a closed pipe returns EPIPE -> `error.Sys`, no death). Ctrl-C handling across the whole
  program is "poll sigfd together with the data fd". A port on `std.sys.Signals` must give an fd or a
  pollable equivalent, or every wait loop in other clusters changes shape. **Blocker candidate** — see §
  "Blockers".
- Quit exit status `128+signo` (SIGTERM 143, SIGHUP 129, SIGQUIT 131).
- `childEnvp`: children never see `AWL_*` variables (e2e tests check keys do not leak).
- `systemTool` order and the never-PATH rule (tests/tui.py and lib.sh set `AWL_TOOL_DIR`).

**Size/risk.** ~250 lines of Blood if `std.sys`/`std.os` cover fds, poll and signals; high risk because
it defines the I/O substrate: raw fds, non-blocking reads, signalfd, fork/exec envp. Medium effort, top
priority, must be probed first.

---------------------------------------------------------------------------------------------------

## 2. buf.zig (248 lines) — `Buf`, formatted append, JSON escaping

**Purpose.** `Buf`: a growable byte buffer backed by one `mmap(PROT_READ|WRITE, MAP_PRIVATE|ANONYMOUS|
NORESERVE)` region of fixed capacity. It never reallocates, so **slices returned by `items()` stay valid
while the buffer grows** (callers depend on this everywhere), appends past capacity are silently
truncated, and `truncate`/`reset` return pages to the kernel with `madvise(DONTNEED)` beyond the first
64 KiB. Plus `escape`/`str`: awl's only JSON string writer (bufm.str is called 87 times repo-wide).

**Globals.** None. (`const Arg = union(enum){ s: []const u8, u: u64, i: i64 }` private.)

**Type.** `pub const Buf = struct { base: ?[*]u8 = null, len: usize = 0, cap: usize }`. All three fields
are read/written directly by other modules: `b.len` everywhere; `j.len = at` (prompts.zig:323),
`head.len -= n` (agent.zig:2278), `region.len = 0`, `scratch.len = sfba.end_index` (mcp.zig),
`b.len = redact.scan(b.items()).len` (llm.zig:221), `region.base.?[0..region.cap]` handed to a
`FixedBufferAllocator` (agent/log/mcp), `msgs.cap`, `out.cap * 6`. A port needs `len()`, `set_len(n)`
(shrink only, no page release), `cap()`, and a way to give "the whole region as scratch".

**Public API.**
- `pub fn init(cap: usize) Buf` — comptime-callable (buffers are container-level vars); no syscall;
  cap = max(cap,1) rounded up to `std.heap.page_size_max` (4 KiB x86_64, 64 KiB aarch64). Lazy: mmap
  happens on first `extend`/`format`.
- `pub fn items(self: *const Buf) []u8` — `base[0..len]`, or empty when never reserved. Mutable slice.
- `pub fn extend(self, n) []u8` — grow by min(n, cap-len), return the new (uninitialised) tail. The
  idiom everywhere for reading a file/pipe: `dst = b.extend(1<<16); n = read(fd, dst); b.truncate(b.len
  - (dst.len - n));`.
- `pub fn add(self, s) void` — append, truncating at capacity. `pub fn byte(self, c) void`.
- `pub fn print(self, comptime fmt, args: anytype) void` — formatted append, truncating at capacity.
  Fast path when every placeholder is `{s}` of a byte slice or `{d}` of an integer <= 64 bits; anything
  else goes to std.fmt. Output must equal std.fmt's (test 5).
- `pub fn free(self) void` — munmap, base=null, len=0 (cap kept; reusable).
- `pub fn full(self) bool` — `len == cap`. Used as "file too big" detector (prompts: 1 MiB; skills
  trust file: 64 MiB).
- `pub fn reset(self) void` = `truncate(0)`.
- `pub fn truncate(self, n) void` — no-op when `n >= len`; else `madvise(DONTNEED)` on pages from
  alignForward(max(n, 64 KiB)) to alignForward(len), set len = n.
- `pub fn escape(out: *Buf, s: []const u8) void` — JSON string body with UTF-8 repair:
  `"`->`\"`, `\`->`\\`, `\n`->`\n`, `\r`->`\r`, `\t`->`\t`; bytes 0x00-0x08, 0x0B, 0x0C, 0x0E-0x1F
  **and 0x7F** -> `\u00XX` (lower-case hex, 4 digits); other ASCII as is; a valid UTF-8 sequence
  (strict `utf8Decode`) copied as is; **every byte that is not part of a valid sequence -> U+FFFD
  (EF BF BD), advancing ONE byte**. `/` is not escaped. Non-ASCII is not `\u`-escaped.
- `pub fn str(out: *Buf, s) void` — `"` + escape + `"`.

**Private.** `reserve` (mmap + `madvise(NOHUGEPAGE)`; `@panic("mmap")` on failure — tests/check.sh:70
requires the release build to print exactly `awl: panic: mmap` and exit 134 under `ulimit -v`),
`format` (std.fmt into the region), `fill` (runtime `{s}`/`{d}` interpreter; `{{`/`}}` escapes; args
text is never re-read as a format), `simple` (comptime classifier of the format string).

**Imports.** `std` only. **Syscalls.** mmap, munmap, madvise(NOHUGEPAGE, DONTNEED).

**Zig techniques.** `comptime fmt` + `anytype` tuple + `inline for` + `@typeInfo` reflection to build a
runtime `[]Arg`; comptime-callable `init` for globals; pointer arithmetic `b + from`; relying on
demand-zero pages (a `Buf.init(1 << 30)` for stdin costs nothing until touched; main creates a 1 GiB
one, image.zig a ~107 MiB one, skills a 64 MiB one).

**Blood mapping (UNVERIFIED).** `std.bytes.Bytes` has `push_byte/push_str/push_bytes/push_u64/push_i64/
clear/truncate/len/view_of/slice_mut/with_capacity` (SKILL.md). Differences that matter:
(a) `Bytes` reallocates on growth, so a view taken before a push is invalidated (Blood traps
`change_under_view`); every awl call site that keeps `items()` across an `add` must be re-read (I list
the ones in my files: prompts.overrideTool copies the tail first — fine; main keeps `prompt =
stdin_b.items()` for the whole run — fine if the Bytes is not touched again).
(b) Silent truncation at capacity is a *feature* used as a limit (`full()`); keep a `cap` field and
enforce it in `add`.
(c) RSS behaviour (tests/check.sh reports idle RSS, peak.sh asserts peak RSS <= 8192 KB over a 50-turn
session): heap `Bytes` that grows by doubling and is never returned will not match `madvise(DONTNEED)`.
An mmap-backed Buf via FFI (`mmap`/`madvise` are libc symbols; std/rt/libc.blood declares them `priv`)
is the faithful port but needs raw pointers (`blood guide ffi`, `@ptr`). Decide once, for all clusters.
(d) `print(fmt, args)`: Blood has string interpolation `"a $x ${e}"` instead of format strings; port
each call site to `b.push_str("..."); b.push_u64(n)` or one interpolated literal. `{d:0>2}`, `{x}`,
`{x:0>4}` need small helpers (`push_dec_pad2`, `push_hex`, `push_hex4`).
(e) `std.json.push_str_with(mut Bytes, str, PutStrOptions{escape_del, escape_non_ascii})` exists
(SKILL.md) and `escape_del: true` matches the 0x7F rule, but it takes `str` (valid UTF-8) and awl needs
the U+FFFD repair on raw bytes, and awl's short escapes are exactly `\" \\ \n \r \t` (no `\b`, `\f`:
0x08 and 0x0C must come out as `\u0008`, `\u000c`). **Write awl's own escape over `[u8]`** (40 lines).

**Tests (5).** escape (`a"b\\\n\x01\xff€` -> `"a\"b\\\\\n\u0001<FFFD>€"`); Buf.init(0) still takes
text; truncate keeps content below n and later adds land right after; print of a 5000-byte `{s}` is
whole; `{s}`/`{d}` equal std.fmt incl. negative i32, maxInt(u64), literal `{{`, text containing `{d}`,
other specs (`{d: >4}`, `{x}`) and truncation at capacity (`"abcde"` of `"abc"+"defg"`).

**Size/risk.** ~200 lines. Risk: medium-high, not for difficulty but because it is the substrate of
everything and because of (a)-(c).

---------------------------------------------------------------------------------------------------

## 3. lex.zig (141 lines) — a one-line-at-a-time syntax tokenizer for colouring

**Purpose.** Classify the next token of a source line into plain/comment/string/number/keyword/call/
type for diff and code-block colouring (used by diff.zig and ui.zig). Language is reduced to three
comment-style bits looked up from a file name or fence tag. State that survives a line: an open
triple-quoted string or `/* */` block.

**Globals.** None mutable. Three `const` tables (strings with space-delimited words):
- `exts` (name + digit, space-separated; digit bit 1 = `#` comments, 2 = `//` and `/* */`, 4 = `--`):
  ` py1 pyi1 python1 sh1 bash1 zsh1 shell1 console1 fish1 rb1 ruby1 pl1 r1 toml1 yaml1 yml1 ini1 conf1
  cfg1 cmake1 mk1 make1 dockerfile1 makefile1 zig2 zon2 c2 h2 cc2 cpp2 hpp2 c++2 cs2 rs2 rust2 go2 js2
  jsx2 mjs2 javascript2 ts2 tsx2 typescript2 java2 kt2 kotlin2 swift2 scala2 dart2 proto2 css2 scss2
  json2 jsonc2 php3 tf3 nix1 lua4 sql4 hs4 elm4 ada4 ` (copy verbatim from lex.zig:9-11).
- `words` (keywords; copy verbatim lex.zig:29-30, note the upper-case SQL/None/True/False/NULL tail).
- `types` (lex.zig:31).

**Public API.**
- `pub const Kind = enum { plain, comment, string, number, keyword, call, type };` (order matters: the
  test indexes `" cs0kfT"` by it.)
- `pub const State = struct { triple: u8 = 0, block: bool = false };` — `triple` is the quote byte of
  an open `"""`/`'''`/` ``` `, 0 = none.
- `pub const Lang = packed struct(u8) { hash, slash, dash, known: bool, _: u4 }`.
- `pub fn langOf(name: []const u8) Lang` — extension after the last `.` of the basename (or the whole
  basename when there is no dot: `Makefile`, `py`), lower-cased, max 14 bytes; search `" " ++ ext` in
  `exts` and require the byte right after to be a digit (so `c` does not match `cc2`; loop continues to
  the next occurrence). Unknown -> all false.
- `pub fn next(s: []const u8, lang: Lang, st: *State, kind: *Kind) usize` — length of the token at
  `s[0]` (s non-empty), sets `kind`, updates `st`. Order of rules (must be kept):
  1. `!lang.known` -> plain, whole line.
  2. `st.block` -> comment up to and including `*/` (or whole rest).
  3. `st.triple` -> string up to and including three of that quote byte.
  4. line comment: `#` (hash) | `//` (slash) | `--` (dash) -> comment, rest of line.
  5. `/*` (slash) -> set block, recurse on `s[2..]`, +2, comment.
  6. quote `"`, `'`, `` ` ``: if `lang.hash` and three in a row -> triple string (recursing for the
     rest; **if s.len == 3 exactly returns 3 with triple left open**); else scan for the closing quote
     honouring `\` escapes; **unterminated -> returns 1 with kind plain** (so `it'` in Rust is plain).
  7. digit -> number: continues over word bytes and over `.` followed by a digit.
  8. word byte (alnum, `_`, or >= 0x80) -> keyword if in `words`; type if in `types` **or first byte is
     upper-case ASCII**; call if next byte is `(`; else plain. Words longer than 16 bytes are never
     keyword/type by table (`among` buffer 18).
  9. else: run of bytes that are neither word bytes nor one of `"'` `` ` `` `#/-` -> plain (first byte
     always consumed).
- `pub fn skip(s, lang, st: *State) void` — run `next` over a whole line only for its state effect.

**Imports.** std only (`std.fs.path.basename`, `std.ascii`, `std.mem`).
**OS.** none.

**Zig techniques.** `packed struct(u8)` (just 4 bools: use a plain `@derive(Copy)` struct);
`while ... else` with `break value`; recursion depth <= 2; out-parameter `kind: *Kind` (return a
`(u64, Kind)` tuple in Blood); space-delimited string tables searched with `indexOf` (a `match` or a
`Set<str>` built once is fine — result must be identical, mind the 16-byte limit in `among` and the
14-byte limit in `langOf`).

**Tests (1).** One test with 9 assertions painting each byte with its kind letter, e.g.
`def slug(text:str) # x` in `a.py` -> `kkk ffff      TTT  ccc`; state across lines for `"""` and `/*`;
`langOf("notes.txt")`/`""` unknown, `src/Makefile` hash, `a.tar.py` known.

**Size/risk.** ~130 lines. Low risk. Pure.

---------------------------------------------------------------------------------------------------

## 4. jint.zig (69 lines) — lenient JSON ints and strict JSON strings for std.json structs

**Purpose.** Wrapper types that plug into Zig's `std.json` typed parsing: `Int(T)` accepts `12`, `"12"`,
`12.0`, `12.00` (models send all three) without pulling in float parsing; `Str` accepts only a JSON
string (std.json would also take an array of numbers for `[]const u8`). Used by agy, llm, log, plan,
session, tools.

**Globals.** `pub const empty = Str{ .v = "" };`

**Public API.**
- `pub fn Int(comptime T: type) type` -> `struct { v: T, pub fn jsonParse(a, source, o) !@This(),
  pub fn parse(s0: []const u8) ?T }`.
  `parse`: trim spaces (only `' '`); if there is a `.`, every byte after the first `.` must be `'0'`
  (so `12.` and `12.000` are 12, `12.5` and `12.0e1` are null), keep the part before it; then
  `parseInt(T, s, 10)` (so `-1` is null for unsigned, overflow is null, `+7`/`1_0` accepted, `""` and
  `.0` null).
  `jsonParse`: next token must be number or string (allocated variants too) else
  `error.UnexpectedToken`; `parse` failing -> `error.InvalidNumber`.
- `pub const Str = struct { v: []const u8, pub fn jsonParse(...) !Str }` — string token only (escapes
  decoded by the scanner; borrowed from the input when no escapes: `.alloc_if_needed`), else
  `error.UnexpectedToken`.

**Zig techniques.** Generic type function; duck-typed `jsonParse` hook with `source: anytype`;
`inline` switch prongs. None of this exists in Blood. **Port as two free functions over a JSON cursor/
value**: `int_of(v) -> Option<u64>` (with a `max` argument for u8/u32) and `str_of(v) -> Option<bytes>`,
and have every typed parse in other clusters call them field by field. `@derive(std.Json)` decoding
(SKILL.md `std.json.decode<T>`) will not give the "12"/12.0 leniency — UNVERIFIED, assume not.
Note JSON string values decoded from model output may contain any Unicode but are valid UTF-8 after
decoding unless the input had lone surrogates (`\ud800`): Zig's scanner behaviour there = WTF-8-ish
bytes; Blood's `Cursor.as_str()` presumably fails `std.json.Bad` — UNVERIFIED, decide a policy
(suggest: replace with U+FFFD).

**Tests (2).** Int: "12", "12.00" -> 12; "12.5", "-1" -> null; struct `{n: Int(u32), m: ?Int(u8)}` from
`{"n":"7","m":3.0}`. Str: `{"a":"x\ny"}` decoded, optional absent -> null/default, `{"a":[1,2]}` ->
UnexpectedToken.

**Size/risk.** ~40 lines. Low, but it fixes the JSON strategy for 6 other modules — decide early.

---------------------------------------------------------------------------------------------------

## 5. wrap.zig (233 lines) — streaming word wrap with hanging indent and SGR carry-over

**Purpose.** `Wrap` consumes one logical line of already-styled text (ANSI SGR inside) in arbitrary
pieces (model output streams byte by byte, possibly splitting UTF-8 sequences and escape sequences) and
emits it through a callback wrapped at width `w`, with: hanging indent taken from the line's leading
blanks and list marker; quote-bar continuation; East-Asian wide characters breakable between each
other; the active SGR styles re-emitted after each soft line break. `marker` classifies a first word
as list item / quote bar (also used by screen.zig:107).

**Globals.** None (tests have a static 4096 buffer).

**Public API.**
- `pub const Mark = enum { none, item, bar };`
- `pub fn marker(word: []const u8) Mark` — strip `ESC ... m` sequences (an ESC with no later `m` ->
  none), keep at most 8 bytes (more -> none); `│` (E2 94 82) -> bar; one of `• ○ ✓ · › ● ✗ ! - * +` ->
  item; 2-4 bytes of digits ending in `.` or `)` (`1.`, `12)`, `123.`) -> item; else none.
- `pub const Wrap = struct { out: *const fn ([]const u8) void, on, w, term, bar, col, gap, hang, quote,
  first, long, word: [1024]u8, n, cols, wide, char, char_len, esc: enum{none,esc,csi,osc},
  style: [96]u8, style_n }` — fields: `on` wrapping active (set false by a line end); `w` wrap width;
  `term` terminal width (for column modulo when a long word overflows physically); `bar` bytes written
  at the start of continuation rows of a quote; `col` current column; `gap` pending spaces before the
  word; `hang` continuation indent; `quote`; `first` still deciding the hang; `long` current word is
  longer than a row (flushed piecewise); `word`/`n`/`cols` pending word bytes and columns; `wide` last
  char was 2 cells; `char`/`char_len` UTF-8 assembly; `esc` escape parser state; `style`/`style_n` open
  SGR sequences since the last reset.
- `pub fn start(x: *Wrap, w: usize, term: usize, bar: []const u8) void` — reset all but `out`;
  **`on = w >= 20`** (narrower: the caller does not wrap; note `feed` itself never checks `on` — the
  caller ui.zig does).
- `pub fn feed(x: *Wrap, s: []const u8) usize` — consume bytes up to and including the first `\n`
  (flush, `on=false`, emit `"\n"`, return index+1) or up to but excluding a `\r` (flush, `on=false`,
  return its index); else all of `s`. Returns bytes consumed.
- `pub fn flush(x: *Wrap) void` — emit pending gap spaces (only if the word has columns) and the word;
  update `col` (wraps modulo `term`: `if col > term: col = (col-1) % term + 1`); scan the emitted word
  for `ESC[...m`: a sequence of length <= 3 (`ESC[m`) or exactly `ESC[0m` clears `style`; others are
  appended (cleared first if they would overflow 96 bytes); reset n/cols/wide.

**Private (algorithm, must be ported exactly — test 1 runs every case at piece sizes 1, 3, 7, 1000).**
- `byte(c)`: space/tab outside an escape -> `space()`, and a tab then pads `gap` until
  `(col+gap) % 8 == 0`. If the word buffer is full (1024) flush. If `wide` and c is ASCII alnum
  (0x20..0x7F and alnum) flush (CJK followed by Latin breaks). Append c. Escape state machine:
  ESC -> `.esc`; `.esc` + `[` -> `.csi`, + `]` -> `.osc`, else none; `.csi` ends at 0x40..0x7E; `.osc`
  ends at BEL, ESC inside goes back to `.esc`. Escape bytes add no columns. ASCII -> `add(1)`.
  UTF-8: a lead byte sets `char_len` (invalid lead -> 1) and `char = 0`; a continuation with `char == 0`
  is ignored (stray); when the sequence is complete: decode (invalid -> cp 0), `w = screen.cells(seq)`;
  if `w == 2` and the word already has columns and `!sticks(cp)` and the word before the char does not
  end in ZWJ (E2 80 8D): split — flush the word before it, start a new word with this char.
  `add(w)`; `wide = (w == 2) or (w == 0 and wide)`.
- `sticks(cp)`: closing CJK punctuation that must not start a row: 3001 3002 3009 300B 300D 300F 3011
  FF01 FF09 FF0C FF0E FF1A FF1B FF1F.
- `add(w)`: `wide=false; cols += w`; if not `long` and `col + gap + cols > x.w`: if `col + gap > hang`
  then `rowEnd()`; `long = hang + cols > x.w`. If `long` flush (emit as it comes).
- `space()`: on the first word(s) of the line (`first and cols > 0`): `m = marker(word)`;
  `first = (col == 0 and word contains "●")` (awl's reply bullet: the hang may be decided by the next
  word); `at = col + gap + (m == none ? 0 : cols + 1)`; if `at*2 < w` { if `col == 0 or m != none`
  { hang = at; quote = (m == bar) } } else if `col == 0` { hang = min(at, 5) }. Then flush, `long =
  false`, `gap += 1`. (Leading blanks: `cols == 0`, so only `gap` grows; the first real word then sets
  hang = gap for plain text, or gap+marker+1 for a list item.)
- `rowEnd()`: if `style_n > 0` emit `ESC[0m`; emit `"\n"`; emit `bar` if `quote` else `hang` spaces
  (max 64); emit the saved `style` bytes; `col = hang; gap = 0`.

**Imports.** `screen.cells` (pure width function; see §fit for its table location) and std
(`std.unicode.utf8ByteSequenceLength/utf8Decode`, `std.ascii`, `std.mem`).
**OS.** none.

**Zig techniques.** Callback fn pointer field (`out`) — in Blood pass `mut out: std.bytes.Bytes` to
`feed`/`flush` and let the caller forward it (the only production user is `ui.prose_line =
Wrap{ .out = &emit }`), or take the closure as a parameter of `feed`. Fixed `[1024]u8` and `[96]u8`
inside the struct; `x.* = .{...}` reset keeping one field; `" " ** 64` comptime repetition.

**Tests (1, 11 cases x 4 piece sizes).** Byte-exact expected outputs for: plain wrap at 20; a line of
exactly 20; `  • ` bullets (hang 4); `12. ` items; a dim `│` quote bar (continuation gets `| `);
indented prose; bold spanning a break (`ESC[0m` before the break, `ESC[1m` re-opened after the indent);
12 leading spaces (hang capped at 5); a URL longer than the row (not broken, own row); CJK text broken
between characters; CJK `。` kept off a row start. Copy the 11 pairs verbatim from wrap.zig:221-231.

**Size/risk.** ~220 lines. Medium-high: tiny state machine, many interacting fields, byte-at-a-time
feeding. Port line by line; do not "simplify".

---------------------------------------------------------------------------------------------------

## 6. fit.zig (204 lines) — fit untrusted text on one terminal row

**Purpose.** Measure and cut text to a column budget for one screen row: tabs expanded to 8-column
stops, wide characters = 2 columns, combining = 0, `…` where cut. Two modes: `add` (command *output*:
escape sequences are dropped whole) and `addRow`/`row` (commands and titles: control bytes become a
space and the rest of an escape sequence stays visible, so nothing can hide part of a command about
to run). `plain` rewrites command output the way a terminal would leave it (escape sequences removed,
`\r`-overdrawn lines collapsed). Security-relevant: this is what stops terminal-escape injection.

**Globals.** `row`'s static: `var b = [_]Buf{Buf.init(64 << 10)} ** 4; var i: usize = 0;` (ring of 4).

**Public API.**
- `pub const Piece = struct { len: usize, cols: usize, show: ?[]const u8 = null };` — bytes consumed,
  columns taken, replacement text (null = the bytes themselves).
- `pub fn piece(s: []const u8, i: usize, col: usize, drop: bool) Piece` — rules in order:
  1. `drop` and `escape(s,i) > 0` -> `{n, 0, ""}`.
  2. `\t` -> k = 8 - col % 8 spaces, k columns.
  3. `\n` or `\r` -> one space.
  4. other C0 (< 0x20) or 0x7F -> drop ? `{1,0,""}` : `{1,1," "}`.
  5. ASCII -> `{1,1}`.
  6. invalid lead byte -> `{1,1,"?"}`.
  7. sequence cut by the end of `s` -> `{rest, 0, ""}`.
  8. invalid sequence -> `{1,1,"?"}`.
  9. cp in 0300-036F, 1AB0-1AFF, 20D0-20FF, FE20-FE2F -> `{len, 0}` (shown, zero width).
  10. cp in {00A0, 1680, 2000-200A, 202F, 205F} -> `{len,1," "}`; 3000 -> `{len,2,"  "}`.
  11. `ui.invisible(cp)` -> drop ? `{len,0,""}` : `{len,1," "}`.
  12. else `{len, screen.cells(seq)}`.
- `pub fn spelled(s, i, b: *[16]u8) ?Piece` — if the char at `i` is invisible or invalid: its spelling
  `\u{hex}` (lower-case, no padding) or `\x{hex}` for an invalid byte, cols = spelling length; null for
  a visible char. (Used by ui.zig to show approval prompts.)
- `pub fn escape(s, i) usize` — length of the escape sequence at `s[i]` (0 if `s[i] != ESC`):
  lone ESC at end -> 1. `ESC [`: up to and including the first byte in 0x40..0x7E; **stops (excluded)
  at a byte < 0x20 or > 0x7E**; cut by end -> rest. `ESC ]`, `P`, `_`, `^`, `X`: up to BEL (included),
  or ESC `\` (included; a bare ESC ends it excluded), or `\n` (excluded); cut by end -> rest.
  `ESC` + 0x20..0x2F: up to the first byte >= 0x30 included (e.g. `ESC ( B`). `ESC` + 0x30-0x4F,
  0x51-0x57, 0x59-0x5A, 0x5C, 0x60-0x7E -> 2. Anything else -> 1.
- `pub fn cols(s) usize` — total columns as `addRow` shows it (drop=false).
- `pub fn prefix(s, w) usize` — bytes that fit in `w` columns (drop=false), at least one piece.
- `pub fn add(b: *Buf, s, w) usize` — output mode (drop=true); returns columns written.
- `pub fn addRow(b: *Buf, s, w) usize` — command/title mode (drop=false).
- `pub fn row(s, w) []const u8` — `addRow` into the ring; valid until the 4th later call.
- `pub fn plain(s: []u8) usize` — in place; returns new length. Escape sequences removed; on `\r`:
  look past following `\r`s and escape sequences; if the next real byte exists and is not `\n`, rewind
  the write position to the start of the current line (overdraw); a trailing `\r` at end of input is
  just dropped (`"50%\r"` -> `"50%"`); `\r\n` -> `\n`.

**Private.** `put(b, s, w, drop)`: `w == 0` -> 0. Tracks `keep = {byte length, columns}` = the last
position where at least one column is still free; when a piece would overflow: truncate `b` to
`keep[0]`, append `…` (E2 80 A6), return `keep[1] + 1`. So a wide char that half-fits is dropped and
the `…` sits one column earlier (`"漢字かな"`, 4 -> `"漢…"`, 3 columns).

**Imports.** `screen.cells` (screen.zig:252), `ui.invisible` (ui.zig:3045), `Buf`, std.unicode.
These two are pure; put them in a leaf namespace. Their exact definitions:
```
// ui.invisible(c: u21) bool — true for:
// 0..0x1f, 0x7f..0xa0, 0xad, 0x34f, 0x61c, 0x115f, 0x1160, 0x1680, 0x17b4, 0x17b5, 0x180b..0x180f,
// 0x2000..0x200f, 0x2028..0x202f, 0x205f..0x206f, 0x2800, 0x3000, 0x3164, 0xfe00..0xfe0f, 0xfeff,
// 0xffa0, 0xfff0..0xfffb, 0x1d173..0x1d17a, 0xe0000..0xe0fff
// screen.cells(c: []const u8) usize — decode one char (invalid -> 1); cp < 0x300 -> 1;
// zero-width "joins" ranges -> 0: 0300-036F 1AB0-1AFF 200B-200F 2060 20D0-20FF FE00-FE0E FE20-FE2F
// 1F3FB-1F3FF; then a "wide" range table -> 2 (starts 1100-115F, 231A-231B, 23E9-23EC, 23F0, 23F3,
// 25FD-25FE, 2614-2615, 2648-2653, 267F, 2693, ... — the rest is in screen.zig:262ff, owned by the
// screen/tui cluster; copy it verbatim); else 1.
```
**OS.** none.

**Zig techniques.** Function-local static ring; `orelse`/`catch return` chains; a switch over ranges
(Blood `match` has guards but "range patterns" are listed under *Not* in SKILL.md's table: write
`if cp >= 0x300 && cp <= 0x36f` chains); in-place compaction of a mutable slice (`plain`) — in Blood
take `mut b: std.bytes.Bytes` or `mut s: [u8]` and return the new length.

**Tests (2).** `add` table of 17 cases + 2 `row` + 1 `cols` (copy fit.zig:169-189 verbatim; includes
Cyrillic, CJK, tab stops, SGR, OSC 52 + C1 CSI `C2 9B` dropped, combining accent, RLO U+202E dropped,
invalid `\xff` -> `?`, a CSI cut by the end; command mode `a ]0;rm -rf b` — BEL shown as a space, ESC
as a space). `plain`: 5 cases (progress bar, SGR, OSC title + OSC 8 hyperlink, unterminated OSC
stopping at `\n`, trailing `\r`).

**Size/risk.** ~190 lines. Medium (UTF-8 decoding by hand over bytes; exact rule order). Pure.

---------------------------------------------------------------------------------------------------

## 7. summary.zig (150 lines) — AWL_SUMMARY run summary JSON

**Purpose.** With `AWL_SUMMARY=<path>` on a plain `-p` run, record tool-call counts and every bash
command with how it ended, and at exit write one JSON object atomically (temp file + rename). Also
holds the last error text (`noteError`) which is used even when the summary is off (`--output-format
json` "error", a subagent's failed result). Documented in docs/embedding.md "Run summary"; checked by
tests/embed.sh:250-290 (key set and values) and e2e.sh.

**Globals.**
| name | init | role |
|---|---|---|
| `version` (pub const) | 1 | the JSON's `"version"` |
| `path` (pub) | `?[]const u8 = null` | set by main from AWL_SUMMARY (only for plain -p) |
| `steps` (pub) | usize 0 | model replies received (agent.zig increments) |
| `names` | `[16][32]u8` | tool names (truncated to 32 bytes) |
| `name_n` | `[16]u8` | their lengths |
| `counts` | `[16]usize` zeros | calls per name |
| `n_names` | usize | |
| `cmds` | `Buf.init(4 << 20)` | comma-separated JSON objects, one per bash call |
| `err_b`, `err_n` | `[1024]u8`, 0 | last error text |
| `ran` (pub) | `Ran = .not_run` | set by tools.zig while a bash call runs; reset by `call` |
| `then_step` (pub) | usize 0 | AWL_PLAN step number of the next call (agent sets, `call` clears) |

**Public API.**
- `pub const Ran = union(enum) { not_run, exited: u32, timed_out, interrupted, background: usize };`
  (also imported by plan.zig).
- `pub fn on() bool` — `path != null`.
- `pub fn noteError(comptime f, a: anytype) void` — format into `err_b`; on overflow `err_n = 1024`
  (intended: the first 1024 bytes of the message; that bufPrint leaves the truncated text in the
  buffer on NoSpaceLeft is my reading of Zig's fixed writer, not something I ran — port as "keep the
  first 1024 bytes").
- `pub fn lastError() []const u8`.
- `pub fn call(name, args, result: []const u8) void` — always clears `then_step` (reads it first);
  returns if off. Counts the name. For `name == "bash"` appends to `cmds`:
  `{"command":<JSON string or null>` — command = first non-null of `command`, `cmd`, `script` in the
  args JSON (parsed leniently: unknown fields ignored; **any parse error or wrong type -> null**) —
  then `,"then":N` if step > 0, then one of `,"exit":N}` | `,"timed_out":true}` |
  `,"interrupted":true}` | `,"background":N}` | `,"not_run":<JSON string>}` where the reason is the
  first line of `result`, at most 300 bytes cut back to a UTF-8 boundary. Then `ran = .not_run`.
- `pub const Status = enum { done, step_limit, deadline, budget, error_, cancelled };`
- `pub fn write(status: Status, exit: u8, session: []const u8, files: anytype, awl: []const u8) void` —
  no-op when off. `files` is duck-typed: needs `.n`, `.buf[i]`, `.len[i]` (tools.PathSet:
  `buf: [64][200]u8, len: [64]u8, n: usize`). Output, byte-exact, one line:
  `{"version":1,"awl":"<version_line>","status":"<done|step_limit|deadline|budget|error|cancelled>",
  "exit":N,"steps":N,"tool_calls":{"name":N,...},"commands":[...],"files_written":["p",...],
  "session":"<path>"[,"error":"<last error>"]}\n` — `error` only when status is `error_` (spelled
  `error`). Key order as shown; no spaces. tool_calls in first-seen order.
  Atomic write: tmp = `<path>.tmp<pid>`; `unlinkat(tmp)`; `open(tmp, O_WRONLY|O_CREAT|O_EXCL|
  O_NOFOLLOW|O_CLOEXEC, 0600)`; write; close; `renameat(tmp, path)`; on rename failure unlink tmp.
  All failures ignored.

**Private.** `count(name)`: names beyond 16 distinct share (and overwrite the name of) slot 15 — its
count keeps accumulating. `notRunReason(result)`.

**Imports.** sys (open, writeAll, close, z), buf (Buf, str), std.json.parseFromSlice with
`std.heap.page_allocator`, std.fmt.bufPrint, `@tagName`.
**Syscalls.** getpid, unlinkat, openat, write, close, renameat. Env: none directly (main reads
`AWL_SUMMARY`).

**Zig techniques.** `anytype` duck typing for `files` (make it a concrete type or pass a
`[view [u8]]`/`Vec`); tagged union `Ran`; `@tagName(status)`; comptime format in `noteError` (in Blood
`note_error(msg: [u8])` — the formatting moves to the callers; the only caller is `ui.err`).
`std.sys.Fs.write_atomic` exists (language.md "Live today") but awl's O_EXCL|O_NOFOLLOW-after-unlink
sequence is a security property (the directory may be writable by sandboxed commands): keep the exact
sequence — UNVERIFIED whether `std.sys.OpenHow` can express O_EXCL|O_NOFOLLOW.

**Tests (1).** notRunReason: first line; empty; 310 bytes -> 300; `"é"*150 + "z"` -> the 150 é (300
bytes; `first[300]` is `z`, not a continuation, so n stays 300); `"a"*299 + "é"` -> 299 a's.

**Byte-exact.** The whole JSON (embed.sh:258 asserts the exact key set; :271 `s['awl'] == awl
--version minus "awl "`; :275-276 `command` is JSON `null` for invalid arguments; `not_run` starts
with the tool's refusal text).

**Size/risk.** ~130 lines. Low.

---------------------------------------------------------------------------------------------------

## 8. owl.zig (172 lines) — the start-screen emblem and its animation

**Purpose.** A 25x15 ASCII-art owl drawn with a 10-level density ramp ` .:-=+*#%@`, shown at TUI start
when the window is big enough, with a 40-frame reveal (climb, then a diagonal shimmer). `paint` emits
only the rows that differ between two frames, using cursor save/restore and synchronized-output mode.

**Globals / constants.**
- `ramp = " .:-=+*#%@"`; `art`: 15 strings (owl.zig:6-22, copy verbatim; rows are right-trimmed, pad
  with spaces to 25); `pub const h = 15; pub const w = 25; mid = 12; indent = "  "; half = 13`.
- `packed_cells`: comptime-built `[98]u8`, the left half + centre column (15 x 13 = 195 cells), two
  4-bit levels per byte (low nibble = even index). Purely a binary-size trick: **in Blood just store
  the full 15x25 level table as a `const` (or compute `levels()` from `art` at startup)**; drop the
  packing and the "packed in half" assertion (keep symmetry + ramp membership tests).
- `pub const frames = 40` (40 ms each — the timer is in tui.zig); `reveal = 24`.

**Public API.**
- `pub fn fits(rows: usize, cols: usize) bool` — `rows >= h + 13 and cols >= w + 2 + 2` (28, 29).
- `pub fn print() void` — the final frame, row by row through `ui.raw` (each row is one `ui.raw`
  call; no newline is added here — `ui.raw` semantics belong to the ui cluster).
- `pub fn paint(b: *Buf, t: usize, was: usize, up: usize) void` — append to `b` the bytes that turn
  frame `was` into frame `t` when the cursor is `up` rows below the emblem's first row: for the first
  differing row `ESC[?2026h ESC7 ESC[?25l ESC[{up-down}A \r` then the row; for later ones
  `ESC[{down}B \r` + row (`down` = rows since the last written one); at the end, if anything was
  written, `ESC8 ESC[?25h ESC[?2026l`. Nothing when no row differs.

**Private.** `levels() [15][25]u8` (mirror the half); `rowAt(b, row, r, t)`: indent, then per cell c:
`dx = |c - 12|`, `delay = (r*2 + dx) / 3`, `shown = (t >= 40) ? l : min(l, t -| delay)`,
`band = r + dx/2`, `pos = (t -| 24) * 2`, `lit = t >= 24 and t < 40 and band + 2 >= pos and band <=
pos`; colour class `want = (shown == 0) ? cur : lit ? 3 : (l <= 3) ? 1 : 2`; on a change emit
`ui.plain()` then `ui.muted()` (1) / `ui.accent()` (2) / `ui.fg()` (3); emit `ramp[shown]`; row ends
with `ui.plain()`. With `ui.color == false` those four return "" (the test relies on it).

**Imports.** ui (plain, muted, accent, fg, raw, color), Buf. Direction owl -> ui is essential.
**OS.** none (escape sequences only: DEC 2026 synchronized output, DECSC/DECRC, cursor hide/show, CUU/
CUD).

**Zig techniques.** comptime block building a table with `@compileError` on a bad character;
`@splat`; saturating `-|`.

**Tests (3).** Symmetry/ramp/packing (packed len 98; `g[6][10] == 0` an eye, `g[9][12] == 9`,
`g[14][12] == 1`); animation monotonic (each cell only climbs the ramp from frame 0 = all spaces to the
art at t >= 23, equality with `art[r]` after trimming) and paint diffs (`paint(1,0)` and
`paint(40,39)` write nothing; `paint(40,0,20)` starts with `ESC[?2026h ESC7 ESC[?25l ESC[20A\r  .#`,
ends with the restore triple, contains exactly 14 `ESC[1B\r`); fits(40,100) / !fits(24,80) /
!fits(40,26).

**Byte-exact.** tests/tui.py greps `2026h`; the frame bytes above.

**Size/risk.** ~110 lines. Low.

---------------------------------------------------------------------------------------------------

## 9. ledger.zig (180 lines) — one-row "ledger" lines for tool calls

**Purpose.** Lay out the one-line record of a tool call: ` <mark> <verb padded to col 12><text>
[  more]   <result parts>  <time>` within a "measure" (at most 103 columns, 80 when the row is short),
deciding what gives way when the window is narrow. Plus time formatting, first-line extraction,
"is this bash command just a search" and "which output lines matter" heuristics. Used by ui.zig.

**Constants.** `pub const margin = 3; pub const quote = 5; object = 12; time_cols = 7; near = 80`.

**Public API.**
- `pub fn measure(w: usize) usize` — `min(w -| 1, 103)`.
- `pub const Part = struct { s: []const u8, role: look.Role = .quiet, bold: bool = false };`
- `pub const Row = struct { mark: []const u8 = "·", role: look.Role = .quiet, verb = "", text = "",
  text_role: look.Role = .text, italic = false, more = "", result: []const Part = &.{}, ms: ?u64 =
  null, clock = false, keep = false, color = true };`
- `pub fn row(b: *Buf, r: Row, w: usize) void` — exact algorithm (ledger.zig:36-83), all quantities in
  columns via `fit.cols`:
  ```
  time  = r.ms ? (r.clock ? clock(ms/1000) : secs(ms)) : ""
  res   = sum(fit.cols(p.s) for p in result)
  left  = 12 + (verb.len > 8 ? verb.len - 8 : 0)          // NOTE: verb.len in BYTES
  more  = fit.cols(r.more)
  needs = left + cols(text) + (more > 0 ? more + 14 : 2) + res + 2 + 7
  m     = needs <= 80 ? min(measure(w), 80) : measure(w)
  end   = m -| 7
  show_time = m >= left + 20 + 7
  res_end   = show_time ? end : m
  show_res  = res > 0 and (res_end >= left + res + 2 + (keep ? 4 : 12) or res_end >= left + res + 2 + cols(text))
  room  = max(((show_res ? res_end - res - 2 : (show_time and time.len > 0) ? end : m) -| left), 1)
  emit: ' ', sgr(role, bold = role == .bad), mark, sgr(.quiet), ' ', addRow(verb, unlimited)
        col = 3 + cols(verb); pad spaces to `left`
        sgr(text_role, italic); text_room = (more > 0 and room > more + 12) ? room - more - 2 : room
        col += addRow(text, text_room)
        if more > 0 and room > more + 12: sgr(.quiet), "  ", more (raw add), col += 2 + more
        if show_res: (color: ESC[0m) pad to res_end - res; each part: sgr(p.role, bold) + addRow(p.s); col += res
        if show_time and time.len > 0: sgr(.quiet), pad while col + time.len < m, time
        if color: ESC[0m
  ```
  `sgr` = `look.on(role, .none, style)` only when `r.color`. `col = 3 + ...` assumes the mark is one
  column wide.
- `pub fn clock(b: []u8, s: u64) []const u8` — whole seconds: 0 -> ""; < 60 -> `"{d}s"`; else
  `secs(s*1000)`.
- `pub fn secs(b: []u8, ms: u64) []const u8` — < 50 -> ""; < 59950 -> `"{(ms+50)/1000}.{(ms+50)%1000/
  100}s"` (one decimal, rounded); else s = (ms+500)/1000: < 3600 -> `"{m}m{ss:0>2}s"`; else
  `"{h}h{mm:0>2}m"`.
- `pub fn firstLine(s0) struct { []const u8, usize }` — trim ` \t\r\n`; first line right-trimmed of
  ` \r`; second value = number of `\n` from the first newline on (= lines after the first).
- `pub fn isSearch(cmd) bool` — false if cmd contains any of `; | & < > `` ` `` \n` or `$(`; the first
  word (up to the first space) must be exactly rg/grep/find/fd/ls and the command must not contain
  ` -exec` or ` -delete`.
- `pub fn matter(body, out: *[6]usize) []usize` — indices (0-based line numbers) of lines worth
  showing: up to 5 non-blank lines that `names` an error (starts with `E  `, or contains
  case-insensitively one of error, fail, panic, exception, fatal, not found, no such, denied, cannot,
  undefined, refused, unexpected) plus the last non-blank line if different; if none, the last up to 6
  line indices ending at the last non-blank line (`end -| 6 .. end`, blank lines inside included);
  empty when all blank.

**Imports.** Buf, fit (cols, addRow), look (Role, Style, on). **OS.** none.

**Zig techniques.** Anonymous tuple return (`struct { []const u8, usize }`); default-valued struct
fields used as named arguments (Blood struct field defaults exist: language.md "Types"); caller-provided
`[16]u8` scratch (return owned `str`).

**Tests (2).** Row layout: `Row{mark "✓", verb "run", text "make wheel", result ["215 lines"], ms
14200, color false}` at w=60 -> `" ✓ run      make wheel" + 21 spaces + "215 lines  14.2s"` (59 cols);
at w=200 -> 80 cols; a 150-char text at 200 -> 103 cols; at w=30 -> `" ✓ run      make wheel"`; CJK
text gets `…` and 59 cols. Times: secs(20)="", secs(580)="0.6s", secs(125000)="2m05s"; isSearch cases;
matter cases `[1,3]`, `[2..7]`, empty.

**Byte-exact.** tests/tui.py matches rows like ` & run      sleep 1.5; : [REDACTED] +job 1 in the
background` and ` ✓ job 1    ... +exit 0 +[12]\.\ds` (regex on spacing: verb column at 12, time
right-aligned).

**Size/risk.** ~150 lines. Low-medium (arithmetic with saturating subtraction — every `-|` must stay
saturating or Blood traps `integer_overflow`).

---------------------------------------------------------------------------------------------------

## 10. plan.zig (301 lines) — AWL_PLAN `then` steps of a bash call

**Purpose.** With `AWL_PLAN=on` the bash tool accepts `then`: up to 8 follow-up commands, each guarded
by the previous command's exit code (default 0) and optionally a text its output must contain. This
module parses/validates `then` from the raw JSON arguments, decides whether a step may run
(`refused`), and textually removes the `then` member from the arguments stored in history (`strip`,
`member`). Execution itself is in agent.zig/tools.zig.

**Globals.** `pub var on = false` (set by main from AWL_PLAN); `pub const max_steps = 8`;
`pub const header_max = 2000`; `bad_b: [200]u8`, `bad_n` (the unknown-key message).

**Public API.**
- `pub const Step = struct { command: []const u8, timeout: ?u32 = null, exit: u32 = 0, contains:
  ?[]const u8 = null };` — slices point into the allocator `a` or the input.
- `pub const Parsed = union(enum) { none, bad: []const u8, steps: []const Step };`
- `pub const schema_then` — a JSON fragment spliced into the bash tool schema; **copy the literal
  byte-for-byte from plan.zig:30** (it starts with `,"then":{"type":"array","description":"commands to
  run after this one ...` and is sent to the model).
- `pub fn parse(args: []const u8, a: std.mem.Allocator, into: *[max_steps]Step) Parsed` —
  1. no top-level `then` member (by `member`) -> `.none`.
  2. parse args as `{command?: string, then?: List}` ignoring unknown top-level fields; failure ->
     `.bad`: the unknown-key message if a step object had an unknown key, else
     `"then must be a list of {command, timeout, exit, contains}"`.
  3. `then` null or empty list -> `.none`. More than 8 -> `.bad "then has more than 8 steps; put the
     rest in a later call"`.
  4. each step: command trimmed of ` \t\r\n` empty -> `.bad "a step's command is empty"`; equal to the
     trimmed root command -> `.bad "a step repeats the command itself"`; `contains ""` -> null;
     `exit` default 0. **The stored `command` is the untrimmed one.**
  Accepted shapes (lenient, all tested): `then` as a JSON array; **or a JSON string containing the
  array** (`"then":"[{\"command\":...}]"`; a string that is not such JSON -> bad); each step an object
  or **a bare string** (= command); optional fields `timeout`/`exit`/`contains` may be `null`;
  `timeout`/`exit` via `jint.Int(u32)` (so `"30"` and `1.0` work); a step object with a missing
  `command` has command "" -> "empty"; **any other key in a step object -> refusal**
  `a step has the key "<key>", which steps do not take: their keys are command, timeout, exit and
  contains` with the key truncated so the message fits 200 bytes and each key byte < 0x20 or >= 0x7F
  replaced by `?` (test: key `\u001b[2J` -> message byte 20 is `?`). Duplicate keys: last wins.
  **`command` given as `null` inside a step -> UnexpectedToken -> generic bad.**
- `pub fn refused(s: Step, ran: Ran, text: []const u8, why: *Buf) bool` — false = may run. Messages
  (appended to `why`, byte-exact, e2e.sh:299 greps the contains one):
  `the command before it exited {d}, not {d}` | `the output before it does not contain "{s}"` (want
  cut to 200 bytes — mind UTF-8 if using str) | `the command before it timed out` | `the command
  before it is still running in the background` | `the command before it was interrupted` | `the
  command before it did not run`. `contains` is a plain byte substring search of the output.
- `pub fn strip(args, out: *Buf) bool` — remove every top-level `then` member (repeats until none);
  on success `out` is reset and filled; with none, false and `out` untouched.
- `pub fn member(s, key) ?[2]usize` — byte range to cut for top-level member `key` in JSON object
  text, including exactly one adjacent comma: if a comma follows the value (after whitespace) the
  range is `[opening quote of key, comma+1)`; else if a previous top-level comma exists `[that comma,
  value end)`; else `[key quote, value end)`. Scanner: tracks `{[`/`}]` depth, skips strings with `\`
  escapes (unterminated string -> null), only keys at depth 1 followed by optional whitespace and `:`.
  The key is compared on raw bytes (`"th\u0065n"` is not recognised — keep).

**Private.** `Raw.jsonParse`, `List.jsonParse` (custom streaming parsers), `unknown(key)`, `ws(c)`,
`valueEnd(s, from)` (end of a JSON value: string end, matching bracket, or for scalars the first
top-level `,`, whitespace or closing bracket).

**Imports.** Buf, jint (Str, Int), `summary.Ran`, std.json (parseFromSliceLeaky, innerParse, token
peeking), std.mem.

**Zig techniques.** Custom `jsonParse` on a token stream; error `error.UnknownField` smuggled through
std.json plus a module-global message buffer; allocator-backed slices returned inside a union. **In
Blood**: walk with `std.json.Cursor` (UNVERIFIED API: `.field(k)?`, `.next_elem()?`, `as_str()`), or
parse to a DOM (`std.json.Value` with `get_view`/`at_view` exists per traps.md) and inspect types by
hand; the leniency rules above are the spec. Return `enum Parsed { None, Bad(str), Steps(Vec<Step>) }`
with owned strings.

**Tests (3).** member/strip (6 cases incl. spaces around colon/comma, nested `then` untouched,
duplicate `then`, value `null`, a `then` inside a string value; result must be valid JSON; untouched
`out` on no member); parse (the 14 shapes above); refused (all Ran variants, messages).

**Byte-exact.** The six `why` texts, the four `.bad` texts and the unknown-key text (they are shown to
the model and matched in e2e.sh: `a step has the key`, `a step repeats`, `then must be a list`,
`the command before it`, `does not contain`), and `schema_then`.

**Size/risk.** ~230 lines. Medium (JSON leniency; text surgery on raw JSON).

---------------------------------------------------------------------------------------------------

## 11. prompts.zig (348 lines) — `/NAME` prompt commands, `/skill:NAME`, model profiles

**Purpose.** Expand a typed `/name args` line into the message to send: prompt files `NAME.md` from
`<project>/.agents/prompts/` (trusted projects only) then `~/.config/awl/prompts/`
(`sys.configPath("awl/prompts")`), built-ins `/review` and `/init`, and `/skill:NAME` which wraps a
skill's SKILL.md body in a `<skill>` block. Lists commands for /help and the picker. Also the
(currently empty) per-model profile table and a helper that rewrites one tool's description inside the
tools JSON.

**Globals/constants.** `builtin`: two entries `{name, body}` — **copy both bodies byte-for-byte from
prompts.zig:15-28** (each is front matter `---\ndescription: ...\n---\n`, one long line, then
`$ARGUMENTS`; Zig multiline strings: lines joined with `\n`, **no trailing newline**).
`pub const profiles = [_]Profile{};` (empty).

**Public API.**
- `pub fn count(dir) usize` — number of directory entries (any type) named `X.md` where `usable(X)`.
- `pub fn load(root, name, out: *Buf) bool` — `usable(name)` (1..64 bytes, no `/` or `.`); first
  readable `<dir>/<name>.md` (project dir only when `skills.project_trusted`), else the built-in.
  Appends to `out`.
- `pub const Kind = enum { prompt, builtin, skill };`
- `pub fn expandLine(root, text, out: *Buf, desc: *Buf) error{ UnknownSkill, TooBig, Unreadable }!?Kind`
  — `text` starts with `/` (caller guarantees len > 1). name = `text[1..first of " \t\n"]`; args =
  the rest trimmed of ` \t\n`.
  - `skill:NAME`: `skills.find(NAME)` else `UnknownSkill`; read the file into a 1 MiB Buf
    (`Unreadable` if it cannot be opened or is hidden by AWL_SANDBOX_HIDE; `TooBig` if the buffer
    filled, i.e. >= 1 MiB); CRLF -> LF in place; drop front matter (`split`); trim ` \t\r\n`; emit
    byte-exact:
    `<skill name="{xml(name)}" location="{xml(path)}">\nReferences are relative to {xml(dir)}.\n\n
    {body}\n</skill>` and, if args non-empty, `\n\n{args}`. `dir` = path minus `/SKILL.md`. The body
    is **not** placeholder-expanded. `desc` gets the skill's description. Returns `.skill`.
  - otherwise `load`; none -> `null` (not a prompt command: the text is sent as typed); else `split`,
    `expand(body, args)`, `desc` = description; `.builtin` if the loaded text is byte-identical to the
    built-in of that name, else `.prompt`. (No CRLF handling for prompt files: front matter must start
    with exactly `---\n`.)
- `pub fn builtIn(name, text) bool`.
- `pub fn split(text) struct { body, description }` — front matter only if text starts with `---\n`
  and a later `\n---` exists; body starts after that `\n---` and one optional `\n`; description = the
  last line starting with `description:` trimmed of spaces, `"` and `'` (inline only, no folding).
  Otherwise body = text, description "".
- `pub fn expand(body, args, out: *Buf) void` — `$ARGUMENTS` -> args; `$1`..`$9` -> the n-th
  whitespace-separated word (` \t\n`) or "" ; then trailing `\n` and spaces of **`out` as a whole** are
  trimmed (note: this also trims whatever `out` held before — callers pass an empty buffer); if no
  placeholder was used and args non-empty, append `\n\n` + args.
- `pub fn list(root, out: *Buf) void` — lines `/name\tdescription\n`: files of the project dir (if
  trusted), then the user dir, then built-ins, each name once (first wins; dedupe by searching `out`
  for `"\n/name\t"` or at the very start); then every skill as `/skill:{name}\t{cut(desc,80)}\n`.
  For files: only entries ending `.md` with len >= 4; names not `usable` are silently dropped by
  `load`; name and description pass through `skills.clean` (control bytes -> `?`) and the description
  through `skills.cut(d, 80)`; **a name longer than ~76 bytes is skipped** (80-byte line buffer).
- `pub const Profile = struct { match: []const u8, suffix: []const u8 = "", tools: []const ToolDesc =
  &.{} }; pub const ToolDesc = struct { name, description };`
- `pub fn pick(table: []const Profile, model) ?*const Profile` — longest non-empty `match` found
  case-insensitively (ASCII) in the model id; first wins on ties.
- `pub fn overrideTool(j: *Buf, from: usize, name, desc) bool` — find
  `"name":"{name}","description":"` at/after `from`, replace the JSON string body up to its closing
  quote (skipping `\x` pairs) with `escape(desc)`; false when absent or key > 96 bytes.

**Private.** `dirs`, `usable`, `readAll(p, out)` (false if `sandbox.userHidden(p)` or open fails; read
errors end the read as EOF), `xml` (`& < > "` -> entities), `lf` (in-place CRLF->LF), `add`.

**Imports.** sys (open, close, read, check, configPath), Buf + `buf.escape`, skills (project_trusted,
find, all, cut, clean), sandbox.userHidden (lazy import).
**Syscalls/paths.** openat(O_DIRECTORY|O_CLOEXEC), getdents64 with an 8 KiB aligned buffer and manual
`dirent64` walking (`reclen`, `name` at offset 19), read, close. Paths: `<root>/.agents/prompts`,
`$XDG_CONFIG_HOME/awl/prompts` or `~/.config/awl/prompts`. Env: via configPath.

**Zig techniques.** getdents64 by hand with `*align(1) linux.dirent64` casts (Blood: `std.sys.Fs.list
(str) -> Vec<std.sys.DirEntry>` — UNVERIFIED; **order of entries = kernel directory order today**,
which decides list order and, for skills, which duplicate wins. `Fs.list` may sort; if it does the
output differs but no test pins the order as far as I found — the e2e skill tests use distinct
names. Flag to the test owner); in-place mutation of a `[]u8`; `raw = "...".*` (mutable copy of a
literal); multiline string literals.

**Tests (6).** expand (`fix $1 in $2, then $ARGUMENTS\n\n` + `parse lib.zig`; no placeholder -> args
appended after `\n\n`; missing `$5` empty and trailing blank trimmed -> `cost`); split; xml escaping;
skill body with CRLF front matter and `$` left alone; pick; overrideTool (escaping, untouched rest,
absent tool).

**Byte-exact.** The `<skill ...>` block (e2e.sh and tui.py grep `<skill name` and `References are
relative`), the built-in prompts, `/name\tdesc` lines.

**Size/risk.** ~250 lines. Low-medium.

---------------------------------------------------------------------------------------------------

## 12. skills.zig (359 lines) — Agent Skills discovery, the system-prompt index, project trust

**Purpose.** Scan skill folders (`<dir>/<folder>/SKILL.md`), parse name/description from YAML front
matter, keep a table for `/skill:NAME`, and append a `# Skills` section (JSON-escaped, because `head`
is the JSON string body of the system message) listing up to 32 model-invocable skills. Also owns the
project-trust state and trust-file helpers, name validation, and control-byte cleaning for anything a
repository wrote that reaches the terminal.

**Globals.**
| name | init | role |
|---|---|---|
| `max_skills` | 32 | listed for the model |
| `max_desc` | 160 | bytes of description listed |
| `table` | `[512]Skill` | every skill found |
| `known` | usize | |
| `store` | `[1 << 20]u8` | string arena for the table (bump pointer `stored`) |
| `note_b`/`note_n`/`note_lost` | `[4096]u8`, 0, 0 | load-time notes; `note_room = 4096 - 64` |
| `project_trusted` (pub) | false | set by main |
| `untrusted`, `untrusted_prompts`, `untrusted_agents` (pub) | 0 | counts found but not loaded |
| `dropped` | 0 | skills past the table's room |

**Public API.**
- `pub const Meta = struct { name, desc: []const u8, model: bool };`
- `pub const Skill = struct { name, desc, path: []const u8, id: [2]u64 };` — id = (dev_major<<32 |
  dev_minor, inode) of SKILL.md, or (0,0).
- `pub fn all() []const Skill`; `pub fn find(name) ?Skill` (exact byte match, first).
- `pub fn parse(text, out: []u8) ?Meta` — text must start with `---`; skip the rest of that line; per
  line (right-trimmed of ` \t\r`) until a line equal to `---` (or end of text — **no closing fence
  needed; only the first 4096 bytes of the file are read by `scan`**): inside a block, lines starting
  with space/tab are joined with single spaces (trimmed), any other line ends the block and is
  processed normally; `disable-model-invocation:` value trimmed of ` \t"'` == `true` -> model=false;
  `name:` -> trimmed, one pair of matching quotes removed; `description:` -> empty or starting with
  `>` or `|` opens a block (the rest of that line is ignored), else inline unquoted value joined. Keys
  must start at column 0. Returns null when no description text was collected (n == 0). The
  description is truncated to `out.len` (callers pass 1024; tests 256). name may be "".
- `pub fn validName(name) bool` — 1..64 bytes of `a-z0-9` and `-`, not at either end, no `--`.
- `pub fn clean(dst: []u8, s) []u8` — each byte < 0x20 (tab included) or 0x7F -> `?`; the two-byte
  sequence `C2 80..9F` (C1 control) -> one `?`; else copied. May be called in place (never longer).
- `pub fn notes() []const u8` — collected notes; if some were lost, appended
  `skills: {d} more note{s} not shown\n`.
- `pub fn offText(buf, n, np, na) []const u8` — e.g. `2 skills, 1 prompt file and 3 AGENTS.md files`;
  only non-zero kinds; singular without `s`; separators: first "", last " and ", middle ", ".
- `pub fn trusts(trust_file, root) bool` — some line (split on `\n`, trailing `\r` removed) equals
  root exactly.
- `pub fn trustedIn(path, root) bool` — read the whole file (up to 64 MiB; larger: note
  `{path}: 64 MiB or more, not read: no folder is trusted` and false); missing/empty path false.
- `pub fn trustPath(buf) []const u8` — `sys.configPath(buf, "awl/trusted")`.
- `pub fn count(dir) usize` — how many skills would load from `dir`; runs `scan` with head=null and
  **resets the table before and after** (so it must be called before `add`; main does).
- `pub fn add(head: *Buf, dirs: []const []const u8) usize` — reset the table, scan each non-empty dir
  in order (the caller, agent.zig, passes project dirs first when trusted), write the index, return
  the number listed. If some were left out: append (escaped) `\n({d} more skill{s} not listed here.)`
  and note `skills: {d} of {d} listed for the model (awl lists 32); /skill:NAME runs any of them`.
- `pub fn cut(s, w) []const u8` — first `w` bytes cut back to a UTF-8 boundary.

**`scan(head, dir, listed)` — exact behaviour.** For each directory entry not starting with `.`:
path = `{dir}/{folder}/SKILL.md` (must fit 1024 bytes else skipped); skipped if
`sandbox.userHidden(path)`; open (skip on failure); `statx(fd, "", AT_EMPTY_PATH, STATX_INO)` for id;
read up to 4096 bytes (one `read`); if `head != null` call `sandbox.showSkill(folder path)` (the
sandbox then lets commands read that folder) — **before** parsing, even when parsing fails; parse
(skip on null); empty name -> folder name; if `!validName`: note
`skill {path}: {name[0..80]} is not a valid name (1-64 of a-z, 0-9, single inner hyphens){"" | "; not
loaded"}` and skip unless "typable" (<= 64 bytes, every byte in 0x21..0x7E); clean the description;
duplicate name: note `skill {name}: {first path} is used, {path} is hidden` unless same (dev,inode)
with inode != 0, and skip; table/store full: `dropped += 1`, note `skill {path}: not loaded, awl keeps
512 skills`; else store. Then (only when `head != null` and `model`): if 32 already listed count it as
left out; on the very first listed skill append (escaped):
`\n\n# Skills\nWhen a task matches a skill below, read its SKILL.md with the read tool (limit 2000)
before you start, then follow it.`; once per directory `\nIn {dir}/<name>/SKILL.md:`; per skill
`\n- {name}{ (folder {folder}) if folder != name}: {cut(desc,160)}{… if cut}`.
All of these go through `bufm.escape` (so a real newline becomes the two bytes `\n` in `head`).
Notes are written through `note`: formatted (max 1200 bytes), cleaned of control bytes, newline
restored at the end; dropped and counted when the 4032-byte room is exceeded.

**Imports.** sys (open, close, read, check, configPath), buf (Buf, escape), sandbox (userHidden,
showSkill — lazy). Direction skills -> sandbox essential (security: hidden files never listed; listed
skills readable in the sandbox).
**Syscalls/paths.** openat O_DIRECTORY, getdents64, statx, read, close. Paths:
`~/.agents/skills/<name>/SKILL.md`, `<project>/.agents/skills/<name>/SKILL.md` (the dir list is built
by agent.zig), trust file `$XDG_CONFIG_HOME/awl/trusted` or `~/.config/awl/trusted`.

**Zig techniques.** Static table + bump string arena (Blood: `Vec<Skill>` of owned strings; keep the
512 and 1 MiB limits as explicit checks because the "not loaded, awl keeps 512 skills" note depends on
them); `for ... else` expressions; in-place `clean(&db, m.desc)`; `anytype` format notes.

**Tests (5).** Front matter (inline quoted, folded `>` block followed by another key, no front matter,
no description -> null, no name -> "", disable-model-invocation true/false); validName table; clean
(`hi ESC]0;T BEL ESC[2J é C2 9B 2J x TAB y` -> `hi ?]0;T? ?[2J é ?2J x?y`); offText 6 cases; trusts
whole-line matching incl. CRLF.

**Byte-exact (e2e.sh greps).** `# Skills`, `more skill`, `is not a valid name`, `is used, ... is
hidden`, `listed for the model`; main's stderr line built from `offText` (`not loaded: the folder is
not trusted`); tui.py: `has 2 skills written by this repository`, `has 1 AGENTS.md file written by
this repository`.

**Size/risk.** ~280 lines. Medium (directory order, the trust semantics, many exact strings).

---------------------------------------------------------------------------------------------------

## 13. reads.zig (392 lines) — "changed since you read it" tracking

**Purpose.** Remember up to 64 files the model `read` in the current context (path as written, real
path, size, content hash, stat signature). Before and after each tool call compare them with the disk;
a file changed by anything other than awl's own write/edit is named once at the end of the next tool
result: `\n[changed since you read it: a.py, b.py]`. Cleared whenever messages leave the context.

**Globals.** `files: [64]File` (each: `show_b [512]u8`, `show_n`, `real_b [1024]u8`, `real_n`,
`seq: u64` (0 = free), `size: u64`, `hash: ?u64`, `sig: ?Sig`, `state: enum{same, changed, told}`);
`clock: u64` (LRU counter); `cur: ?*File` (the file this call touched); `hash_max = 64 << 20`;
`listed_max = 20`; `hashFile`'s static 64 KiB read buffer.

**Public API.**
- `pub const Sig = struct { ino: u64, dev: u64, size: u64, mtime: i128, ctime: i128, settled: bool }`
  — times in ns; `eql` ignores `settled`. Blood has no i128: store `(sec: i64, nsec: u32)` pairs.
- `pub fn clear() void` — forget everything.
- `pub fn sign(path) ?Sig` — `statx(AT_FDCWD, path, 0, STATX_BASIC_STATS)` (follows symlinks); dev =
  major<<32|minor; `settled` = `now(REALTIME) - max(mtime, ctime) > 20 ms`. null when stat fails.
- `pub fn saw(path, real, sig: ?Sig, b: []const u8) void` — called by the read tool: ignored when
  path > 512 or real > 1024 bytes or `awlsOwn(real)`; reuse the record with the same `real`, else evict
  the smallest `seq` (free slots have 0) and reset its state to `.same`; store names, `touch`,
  `holds(b.len, hashOf(b), sig)`.
- `pub fn wrote(real, parts: []const []const u8) void` — awl's own write/edit put the concatenation of
  `parts` there: only if tracked; `touch`; `holds(n, hash of the concatenation (null if > 64 MiB),
  sig = (n > hash_max) ? sign(show) : null)`.
- `pub fn check(known: ?[]const []const u8) void` — for each tracked file in state `.same`:
  `now = sign(show)`; unchanged signature (both non-null and eql) -> skip. `told` = `known == null`
  (everything counts as told) or some text in `known` `names` the file. File gone -> state = told ?
  `.told` : `.changed`. If `!told and size differs` -> `.changed` without reading. Else `h =
  hashFile(show)`; if `told or (h != null and h == f.hash and size equal)` -> `holds(size, h, now)`
  (accept as the new baseline) else `.changed`.
- `pub fn words(a: Allocator, args) []const u8` — tool-call JSON arguments as matching text: if there
  is no backslash, `args` itself; else every JSON string token decoded and joined with `\n` (keys
  included); on any scan error, `args`.
- `pub fn begin() void` — `cur = null; check(&.{})` (empty list: nothing is told).
- `pub fn note(out: *Buf, tool: []const u8, ok: bool) void` — for each `.changed` file: state ->
  `.told`; first `\n[changed since you read it: `, then `, ` between; the path with bytes < 0x20 and
  0x7F shown as a space; if it is `cur` and the call succeeded: state -> `.same` and a suffix
  ` (shown here as it is now)` (tool "read") | ` (before this edit)` ("edit") | ` (before this write
  replaced it)` (anything else); else if it no longer exists ` (gone)`. At most 20 are listed, then
  `, and {d} more`; closing `]`. Nothing when none. Order = slot order.

**Private.** `File.holds(size, hash, sig)`: keeps `sig` only if it is `settled` or there is no hash
(else null, forcing a content check next time — a file written within the last 20 ms can change again
without its times moving). `hashOf(b)` (null above 64 MiB), `hashFile(path)` (open O_NONBLOCK|
O_CLOEXEC, must be a regular file, read in 64 KiB pieces, null above 64 MiB or on error), `find(real)`,
`awlsOwn(real)` (starts with `/tmp/awl-{pid}-`, or basename equals the basename of
`session.view_path`), `touch(f)` (bump clock, `.told -> .same`, set `cur`), `names(text, path)`
(the basename occurs in `text` not preceded by a word byte or `.` and not followed by a word byte or by
`.`+word byte; or the extension occurs preceded by `*` and not followed by a word byte — `*.py`),
`word(c)` (alnum, `_`, `-`, >= 0x80).

**Imports.** sys (z, open, close, read), session.view_path, Buf, `std.hash.Wyhash`, std.json.Scanner,
std.fs.path (basename, extension). Tests import tools (run, undoLast) and undo (newTurn) — those tests
are integration tests of the read/edit/write/bash/fetch tools and belong with the tools cluster.
**Syscalls.** statx (path and fd), clock_gettime(REALTIME), openat, read, close, getpid.

**Zig techniques.** `?*File` into a static array (use an index `Option<u64>`); i128 time arithmetic;
optional-of-struct comparisons; `for ... else` as expression. The hash is never stored or shown, so
any good 64-bit hash works (`std.hash.Xxh64` — UNVERIFIED API `new(seed)/update/finish`); the
streaming and one-shot results must agree (`wrote` hashes parts, `check` hashes the file).

**Tests (7).** Five end-to-end through `tools.run` (named once until read again; awl's own write/edit
is no change but a change before them is, with the three suffixes; /undo; same content rewritten or
chmod is no change; names matched as the shell gets them incl. `\u00e9` and line continuation); two
unit-level (`names` table of 8; 66 files -> LRU keeps 64, the note lists 20 and `, and 44 more]`, a
newline in a file name shown as a space so the note has exactly one `\n`; clear forgets).

**Byte-exact.** e2e.sh:426-428 expects exactly `[changed since you read it: a.py]`.

**Size/risk.** ~250 lines without the integration tests. Medium: statx fields (ino, dev major/minor,
mtime+ctime ns) — `std.sys.Stat` has `len` (traps.md) but ino/ctime are UNVERIFIED; may need an FFI
`statx`/`fstat`.

---------------------------------------------------------------------------------------------------

## 14. selcopy.zig (303 lines) — copy on select (Wayland PRIMARY -> clipboard)

**Purpose.** In the inline TUI awl leaves the mouse to the terminal; to still get "select = copy" on
Wayland it runs `wl-paste --primary --watch wc -c` (one byte-count line per PRIMARY change), and when
a change arrives while awl's terminal is known to have focus it runs `wl-paste --primary --no-newline
--type text`, reads up to 256 KiB without blocking (pipe polled by the main wait), and hands the text
to the TUI to put on the clipboard. Fails closed on unknown focus, focus out, Ctrl-Z/fg.

**Globals.** `fd` (watcher stdout, -1), `pid`, `cont_fd` (signalfd for SIGCONT, -1), `lines` (count
of change lines; the first is the pre-existing selection), `part [32]u8` + `part_n` (unfinished line),
`cap_fd`, `cap_pid`, `cap_until` (ns deadline), `cap: Buf`, `cap_on`;
`pub const max_bytes = 256 << 10`; `cap_ns = 5 s`.

**Public API.**
- `pub fn enabled() bool` — `AWL_COPY_SELECT != "off"`.
- `pub fn start() void` — no-op if already started, disabled, no `WAYLAND_DISPLAY`, or any of `TMUX`,
  `STY`, `ZELLIJ` set, or `wl-paste`/`wc` not found by `sys.systemTool`. Blocks SIGCONT and opens a
  signalfd for it; spawns the watcher in its own session.
- `pub fn stop() void` — abort a capture; close fd; SIGTERM the watcher; reap.
- `pub fn pollFd() sys.fd_t` — the capture pipe while capturing, else the watcher fd (-1 none).
- `pub fn busy() bool` — capturing.
- `pub fn discard() void` — abort + drain the watcher backlog.
- `pub fn resumed() void` — if a SIGCONT was received: `agents.setFocus(.unknown)` and `discard()`.
- `pub fn expire() void` — abort a capture older than 5 s.
- `pub const Got = union(enum) { none, later, copy: []const u8, too_large };`
- `pub fn ready(keys_waiting: bool) Got` — `resumed()`; keys waiting -> `.later`; capturing ->
  `reading()`; else drain: newest size or `.none`; not `wanted(agents.focus)` -> `.none`; size >
  max_bytes -> `.too_large`; else spawn the capture child, set the 5 s deadline, `.none`.
- `pub fn done() void` — free the captured text after `.copy` was consumed.
- `pub fn wanted(focus: agents.Focus) bool` — `focus == .in`.
- `pub fn lineCount(t) usize` — `count("\n" in trimEnd(t, "\n")) + 1`.

**Private.** `spawn(argv, own) ?Child{fd,pid}`: `pipe2(O_CLOEXEC|O_NONBLOCK)`; fork; child: if `own`
`setsid()`, `prctl(PR_SET_PDEATHSIG, SIGTERM)`, exit if the parent already changed; stdin and stderr =
`/dev/null`, stdout = pipe write end, **`fcntl(1, F_SETFL, 0)` to make the child's stdout blocking**,
`sys.unblockAll()`, `execve(argv[0], argv, sys.childEnvp(sys.envp))`, `exit_group(127)`; parent closes
the write end. `reap` (wait4 retrying EINTR). `abort` (close, **`sys.event_fd = fd`** so waits poll
the watcher again, SIGKILL, reap, free). `drain` (non-blocking reads of 256 bytes; EAGAIN ends; EOF or
another error -> `stop()`). `feed(data) ?usize` (parse byte-count lines; a line longer than 32 bytes
parses as 0; `lines > 1 and size > 0` -> newest). `reading()` (16 KiB chunks; over 256 KiB ->
`.too_large`; at EOF close, wait4, non-zero status or empty -> `.none`, else `.copy`).

**Imports.** sys (getenv, systemTool, check, close, unblockAll, childEnvp, envp, nowNs, event_fd), Buf,
agents (Focus, focus, setFocus). Cycle selcopy <-> agents: selcopy needs only the focus enum/state.
**OS.** sigprocmask, signalfd, pipe2, fork, setsid, prctl, getpid/getppid, open, dup2, fcntl, execve,
exit_group, kill, wait4, read. Programs: `wl-paste`, `wc` (absolute paths from systemTool). Env:
`AWL_COPY_SELECT`, `WAYLAND_DISPLAY`, `TMUX`, `STY`, `ZELLIJ`, `AWL_TOOL_DIR`.

**Zig techniques.** fork+exec by hand with fd plumbing; `[8:null]?[*:0]const u8` argv; non-blocking
pipe polled by a foreign loop (the fd is exported). Blood: `std.sys.Process.run_status(Command)` is
synchronous (grep) — a long-lived child with a pollable stdout, own session, PDEATHSIG and a filtered
environment is UNVERIFIED and is the same requirement the tools/sandbox cluster has for bash jobs.

**Tests (3).** wanted; feed (first line ignored, cleared selection none, a line split over reads,
oversize passes through, burst -> newest non-zero... note `"3\n4\n5\n0\n"` -> 5); lineCount.

**Byte-exact.** tests/tui.py drives this with a fake `wl-paste` in `AWL_TOOL_DIR`; the argv
(`--primary --watch <wc> -c`, `--primary --no-newline --type text`) must match what the fake expects.

**Size/risk.** ~220 lines. Medium-high only because of process control; pure parts are trivial. Can
be ported last or stubbed (`start` no-op) without affecting anything but the tui.py copy-on-select
checks.

---------------------------------------------------------------------------------------------------

## 15. look.zig (384 lines) — colours: roles, tints, terminal colour queries

**Purpose.** The colour model. A semantic `Role` (text, quiet, ok, bad, keyword, ...) on a background
`Tint` (diff add/del, user message, ask, cap) plus bold/underline/italic is turned into one SGR
sequence at one of three depths: mono (NO_COLOR), 16 colours, or truecolor with colours computed from
the terminal's real foreground/background/palette (queried with OSC 10/11/4) so that contrast >= 4.5.
Also parses the terminal's answers out of the key input stream (in pieces), and the cursor-position
report used by the TUI.

**Globals.**
| name | init | role |
|---|---|---|
| `mono` (pub) | false | set by main from NO_COLOR |
| `truecolor` | false | COLORTERM/TERM says 24-bit |
| `bg` | `?Rgb = null` | terminal background once learned |
| `fg` | `{200,200,200}` | terminal foreground |
| `hues` | red{224,90,100} green{120,180,90} yellow{210,160,80} blue{90,140,230} magenta{170,130,220} cyan{60,160,180} | palette 1..6, overwritten by OSC 4 answers or `theme` |
| `themed` | 6 x false | hue fixed by the user's theme (OSC 4 must not overwrite) |
| `waiting` (pub) | false | colour answers outstanding (ends at the DA1 reply) |
| `cursor_row` (pub) | `?usize = null` | row from the last CPR answer (0-based) |
| `cursor_asks` | 0 | outstanding CPR questions |
| `asked` | false | colour question was sent |
| `part`, `part_n` | `[96]u8`, 0 | an answer cut by a read boundary |
| statics | `on`: `[16][72]u8` ring; `chip`: `[72]u8` | returned-slice storage |

**Public API.**
- `pub const Role = enum { text, strong, quiet, faint, live, ok, bad, you, keyword, call, type, string,
  number, comment, code };`
- `pub const Tint = enum { none, user, add, add_word, del, del_word, ask, ask_head, cap };`
- `pub const Rgb = [3]u8; pub const Depth = enum { mono, sixteen, full };`
- `pub fn depth() Depth` — mono if `mono`; full if `truecolor and bg != null`; else sixteen.
- `pub fn dark() bool` — `bg` unknown -> true; else `lum(bg) < 0.18`.
- `pub fn theme(name, c: Rgb) void` — name `accent` -> blue; else a hue name
  (red/green/yellow/blue/magenta/cyan) — **but the literal name `blue` is rejected** (only `accent`
  sets blue); unknown names ignored. Marks it themed.
- `pub fn contrast(a, b: Rgb) f32` — WCAG ratio `(max+0.05)/(min+0.05)` over `lum`.
- `pub const Style = struct { bold, under, italic: bool = false };`
- `pub fn on(r: Role, t: Tint, st: Style) []const u8` — one SGR sequence (ring slot). Exact grammar:
  `ESC[0` then, in this order:
  `;1` if `st.bold` or (depth != full and t is add_word/del_word) or (mono and r is bad/you);
  `;3` if `st.italic` or (r == comment and depth != mono);
  `;4` if `st.under` or (depth != full and word tint);
  then by depth — mono: `;2` for quiet/faint/comment; sixteen: text/strong/call/type "", quiet/comment/
  faint `;2` only when `dark()`, live `;34`, ok `;32`, bad `;31`, you `;33`, keyword `;35`, string/
  number/code `;36`; full: `back = tintRgb(t)`; `;38;2;R;G;B` with `roleRgb(r, back)` unless (r == text
  and t == none); `;48;2;R;G;B` when t != none;
  then `;7` if `t == cap and depth != full`; then `m`.
- `pub fn chip(r: Role) []const u8` — a reversed label: not full -> `on(r, none, {})` + `ESC[1;7m`;
  full -> `ESC[0;1;38;2;{c};48;2;{back}m` with back = roleRgb(r, bg), c = toward(bg, back, 4.5).
- `pub fn tinted(t: Tint) bool` — `t != none and depth() == full`.
- `pub fn question() []const u8` — decide `truecolor` (COLORTERM `truecolor`/`24bit`, or TERM contains
  ghostty/kitty/alacritty/foot/wezterm/direct); return "" if mono, not truecolor, or TERM == `dumb`;
  else set waiting/asked and return (byte-exact) `ESC]10;?ESC\ ESC]11;?ESC\ ESC]4;1;?ESC\ ... ESC]4;6;?
  ESC\ ESC[c` (OSC 10, 11, 4;1..6 each ST-terminated, then DA1).
- `pub fn cursorQuestion() []const u8` — `cursor_row = null; cursor_asks += 1;` returns `ESC[6n`.
- `pub fn take(b: []u8, n0: usize) usize` — filter terminal answers out of the `n0` input bytes in
  `b` (in place), return the new length. No-op unless a question is outstanding. First prepends a
  saved partial answer (`part`) to the buffer (shifting the data; clipped to `b.len`). Then for each
  ESC: `answer(s)` -> null (incomplete): save `s` into `part` (if it fits 96) and cut the buffer there
  (if it does not fit, leave everything); 0: not an answer, continue after it; n: remove n bytes.
- `pub fn pretend(b: ?Rgb, f: Rgb) void` — test/demo hook: set bg/fg and truecolor = (b != null).

**Private (exact maths — test 3 checks contrast >= 4.4 for every role on every tint on four themes).**
- `lum(c) f32` = sum over channels with weights 0.2126, 0.7152, 0.0722 of
  `v * (v * (v * 0.305306011 + 0.682171111) + 0.012522878)` where v = x/255 (a cubic sRGB->linear fit).
- `mix(a, b, t: u32) Rgb` = per channel `(a*(256-t) + b*t) >> 8` (t in 0..256).
- `toward(c, back, want)` — mix c toward white (if `lum(back) < 0.18`) or black in steps of t = 0, 8,
  ..., 248 and return the first with `contrast >= want`; else the end colour.
- `faded(c, back, want)` — if contrast(c, back) < want -> toward; else mix c toward `back` in steps of
  8 while contrast stays >= want, return the last that did (`t - 8`).
- `tintRgb(t)` (needs bg): none -> bg; percentages p (as `p*256/100`) of a hue mixed into bg:
  user blue 14 dark / 10 light; add green 13; add_word green 33; del red 13/10; del_word red 34/24;
  ask yellow 12/13; ask_head yellow 20/24; cap **fg** 18/14.
- `roleRgb(r, back)`: text toward(fg, 4.5); strong toward(fg, 12.5); quiet, comment faded(fg, 4.6);
  faint faded(fg, 2.1); live, call toward(blue, 4.5); ok, string green; bad red; you, number yellow;
  keyword magenta; type, code cyan.
- `answer(s) ?usize` (s starts with ESC): len < 2 -> 0. `ESC[`: if a CPR is outstanding and s[2]
  exists and is not `?` -> `cursorAnswer`; else if not waiting -> 0; s[2] present and not `?` -> 0;
  len == 2 -> 0 (**sic: a bare `ESC[` at the end is treated as not-an-answer, not as incomplete**);
  scan from index 3: `c` ends it (`waiting = false`, DA1 reply consumed); digits and `;` continue;
  anything else -> 0; ran out -> null. `ESC]`: s[2] present and not `1`/`4` -> 0; scan from index 2
  for BEL or ESC: ESC as the last byte -> null; `learn(s[2..i])`; consumed = i+1 (BEL) or i+2 (ESC \);
  a byte < 0x20 or position > 94 -> 0; ran out -> null. Other -> 0.
- `cursorAnswer(s) ?usize`: `ESC[row;colR` digits (each capped at 9999); malformed -> 0; incomplete ->
  null (but `ESC[` + nothing -> 0); on `R` with k==1 and row != 0: `cursor_asks -= 1`; only when it
  reaches 0 set `cursor_row = row - 1` (so only the answer to the last question counts).
- `learn(s)`: find `rgb:`; three `/`-separated hex fields of 1..4 digits, each scaled `v * 255 / (16^n
  - 1)`; `10;` -> fg, `11;` -> bg, `4;N;` with N in 1..6 -> `hues[N-1]` unless themed.

**Imports.** sys.getenv only (`COLORTERM`, `TERM`); std (`std.meta.stringToEnum`, `std.Io.Writer.fixed`,
`std.mem.copyBackwards/copyForwards`).
**OS.** none (escape sequences; the queries are written by tui.zig).

**Zig techniques.** `f32` arithmetic (Blood has f32/f64; `x.to_f64()`/`to_f32()` UNVERIFIED — results
must match within the 8-step search, so use f32 and the same operation order, or verify with the
contrast test); enum <-> string (`stringToEnum`), `@intFromEnum` indexing; overlapping in-place moves
(`copyBackwards`/`copyForwards`) inside a caller buffer; static ring of 16 result buffers (callers
do things like `b.add(look.on(...))` immediately — return an owned small `str`, <= 23 bytes inline for
most 16-colour sequences).

**Tests (4).** Cursor row (an unsolicited `ESC[3;1R` is left in the keys; with two questions only the
second answer sets the row; an answer split over two reads; nothing left in the keys); colour answers
removed from the key stream, in pieces, with ST and BEL terminators, DA1 `ESC[?62;22c` ends the wait
and a later `ESC[?1c` stays, late OSC 4 answers still learned (fg {c0,ca,f5} from 4-digit fields, bg
{1f,ff,00}); contrast >= 4.4 for all roles but faint on all 9 tints for 4 themes; 16-colour strings
(`on(.bad, .del, {})` == `ESC[0;31m`, `on(.keyword, .add_word, {})` == `ESC[0;1;4;35m`) and under mono
no `;3`, no `48;`.

**Byte-exact.** Every SGR string (tui.py compares screen cells/attributes through a terminal emulator,
so the exact parameter order matters less than the resulting attributes, but the unit tests pin the
strings); the `question()` bytes.

**Size/risk.** ~300 lines. Medium (float maths; the answer parser's exact incomplete/not-an-answer
distinctions).

---------------------------------------------------------------------------------------------------

## 16. image.zig (441 lines) — images for the model (paste, @file, read)

**Purpose.** Two holding areas for images as base64 data URLs: `pending` (pasted or @-attached for the
next user message; each has an `[image N]` marker in the draft) and `seen` (images the model's `read`
tool opened during a step, delivered as one extra user message after the step's tool results, since
OpenAI-style APIs accept image parts only in user messages). Plus JSON-text surgery on stored messages
(merge/unmerge/strip/urlBytes), clipboard reading via wl-paste/xclip, and `capture`: run a program and
collect its stdout with a size cap, a deadline and optional Ctrl-C cancellation (also used for
poppler by tools.zig and by mcp.zig).

**Globals / constants.**
- `pub const max_bytes: usize = 10 << 20` (per image, raw); `pub const max_images = 8`;
  `pub const est_bytes: usize = 6000`; `pub const max_request_bytes: usize = 20 << 20`.
- `pending: [8]Pending{mime, url: Buf}`, `n_pending`.
- `pub var vision = true` (AWL_VISION=0 or the server refused — set elsewhere);
  `pub var listed = false`.
- `pub const unsure = " (if you see no image, the server dropped it: say so)";`
  `pub const no_vision = "this model cannot see images here (its server says so, or AWL_VISION=0)";`
- `seen = Buf.init(8 * (max_bytes / 3 * 4 + 256))` (~107 MiB virtual), `seen_names =
  Buf.init(8 * 4200)`, `n_seen`.
- `pub const seen_prefix = "[Images from read: ";`
  `pub const seen_json = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" ++ seen_prefix;`
- `part_open = ",{\"type\":\"image_url\",\"image_url\":{\"url\":\"";`

**Public API.**
- `pub fn mimeOf(b) ?[]const u8` — magic bytes: `89 50 4E 47 0D 0A 1A 0A` png; `FF D8 FF` jpeg;
  `GIF87a`/`GIF89a` gif; `RIFF....WEBP` webp; else null.
- `pub fn count() usize`.
- `pub const AddError = error{ NotImage, TooLarge, TooMany };`
- `pub fn add(bytes) AddError!usize` — checks in this order: mime, size > 10 MiB, 8 already held;
  stores `data:{mime};base64,{standard base64 with padding}`; returns its 1-based number.
- `pub fn reset() void`; `pub fn marker(n, buf) []const u8` -> `[image {d}]`.
- `pub fn partsLen() usize` — sum of (url.len + 64).
- `pub fn writeParts(text, out: *Buf) usize` — for each held image whose marker occurs in `text`
  (plain substring: `[image 1]` also matches inside `[image 1]x`; `[image 10]` cannot exist):
  `,{"type":"image_url","image_url":{"url":"<data url>"}}`; then forget all; returns the count.
- `pub fn attach(bytes, name) (AddError || error{TooMuch})!void` — same checks, then `TooMuch` if the
  accumulated base64 would pass 20 MiB; appends the part to `seen` and `name` to `seen_names`
  (`, `-separated, raw).
- `pub fn seenCount() usize`; `pub fn seenLen() usize` (`seen.len + seen_names.len * 6 + 128`).
- `pub fn takeSeen(out) void` — `{"role":"user","content":[` + writeSeen + `]}`.
- `pub fn writeSeen(out) void` — `{"type":"text","text":<JSON string of "[Images from read: a, b]">}`
  followed by the parts; then `dropSeen()`.
- `pub fn seenText(out) void` — `[Images from read: {names}]`.
- `pub fn dropSeen() void`.
- `pub fn merge(seen_msg, next, out) bool` — only when `seen_msg` starts with `seen_json` and ends
  with `]}` and `next` starts with `{"role":"user","content":` and ends with `}` and its content value
  is a JSON string (`"..."`) or an array (`[...]`): writes
  `{"role":"user","content":[` + (string -> `{"type":"text","text":<the string literal>}` | array ->
  its elements) + `,` + the seen message's parts + `]}`. Else false, nothing written.
- `pub fn unmerge(m, out) void` — if `m` is a merged message (starts with the user-array head, not
  with `seen_json`, and contains `,{"type":"text","text":"[Images from read: `): writes the images
  message back (`{"role":"user","content":[` + everything after that comma). Else nothing.
- `pub fn strip(m, note, out) usize` — copy `m` replacing each `{"type":"image_url" ... "}}` object by
  `{"type":"text","text":"<note>"}` (note is inserted raw); returns how many.
- `pub fn urlBytes(json) struct { bytes: usize, n: usize }` — only for messages starting with
  `{"role":"user","content":[`: counts each `"url":"data:` and the bytes up to the closing quote.
- `pub fn clipboard(out: *Buf, why: *[]const u8) bool` — tool = `wl-paste` if WAYLAND_DISPLAY is set
  else `xclip` (via `sys.systemTool`); missing -> why `no wl-paste to read the clipboard (install
  wl-clipboard)` / `no xclip to read the clipboard (install xclip)`. List types (`wl-paste
  --list-types` | `xclip -selection clipboard -t TARGETS -o`, cap 64 KiB, 5 s) — failure -> `the
  clipboard could not be read`. First of image/png, image/jpeg, image/webp, image/gif present as a
  whole trimmed line -> fetch (`wl-paste --no-newline --type MIME` | `xclip -selection clipboard -t
  MIME -o`, cap 10 MiB + 1, 5 s); none -> `no image on the clipboard`; fetch failure -> `the clipboard
  image could not be read`.
- `pub fn capture(argv: [*:null]const ?[*:0]const u8, in_fd: i32, jail: bool, int: bool, out: *Buf,
  cap: usize, ms: u64) error{Cancel}!bool` — pipe2(O_CLOEXEC); fork; child: stdin = `in_fd` or
  /dev/null, stdout = pipe, stderr = /dev/null, unblock signals, then either
  `sandbox.execIn(argv, sandbox.envp(sys.envp), "/", -1, false)` (jail) or `execve(argv[0], argv,
  sys.childEnvp(sys.envp))`; `exit_group(127)`. Parent: poll {pipe, `sys.sigfd` if `int` else -1}
  until the deadline; sigfd readable -> `sys.drainSignals()`, cancelled; read 64 KiB chunks; output
  over `cap` -> fail. On failure SIGKILL the child; always wait4. Returns `error.Cancel` if cancelled,
  else `ok and exit status == 0` (raw wait status compared to 0). Output read before a failure stays
  in `out`.

**Private.** `hasLine(list, want)` (lines split on `\r\n`, trimmed of spaces/tabs, exact match).

**Imports.** sys (getenv, systemTool, close, read, check, nowNs, sigfd, drainSignals, unblockAll,
childEnvp, envp), sandbox (execIn, envp), Buf, `buf.str`, `std.base64.standard.Encoder`.
**OS.** pipe2, fork, open /dev/null, dup2, execve, exit_group, poll, read, kill, wait4. Programs:
`wl-paste`, `xclip`. Env: `WAYLAND_DISPLAY`, (`AWL_VISION` read elsewhere). Wire format: OpenAI chat
`image_url` content parts with `data:` URLs.

**Zig techniques.** JSON manipulated as text with exact prefixes — **this only works because awl
itself wrote those messages with fixed key order and no whitespace; the message writers in the
agent/session cluster must keep producing exactly `{"role":"user","content":"..."}` and
`{"role":"user","content":[{"type":"text","text":"..."},...]}`**. Error-set union
(`AddError || error{TooMuch}`); out-parameter `why: *[]const u8`; a Buf sized for the worst case up
front (virtual only).

**Tests (8).** mimeOf; writeParts (two added, a non-image refused, only the marked one written:
`,{"type":"image_url","image_url":{"url":"data:image/gif;base64,R0lGODlh"}}`, all forgotten);
hasLine; urlBytes; attach+takeSeen (exact JSON incl. an escaped `"` in a file name, PDF refused);
strip; merge/unmerge round trip (string and array `next`, refusals); capture (`/bin/sh -c "sleep 0.2;
echo hi"` with a pre-loaded fake sigfd: completes when `int` false, `error.Cancel` when true).

**Byte-exact.** All JSON fragments above; `seen_prefix` (e2e.sh greps `Images from read`); `no_vision`
(e2e.sh greps `cannot see images`); `no image on the clipboard` (tui.py).

**Size/risk.** ~330 lines. Medium: text parts are easy; `capture` shares the fork/exec/poll
substrate with selcopy and the tools cluster.

---------------------------------------------------------------------------------------------------

## 17. redact.zig (1156 lines; ~750 code, ~400 tests) — credential redaction

**Purpose.** One linear pass over a mutable byte buffer replaces high-confidence credential shapes
with `[REDACTED]` in place (never longer: every shape is >= 10 bytes), before tool output reaches the
model, the session file or the screen. Shapes: PEM private-key blocks (whole, cut off, line-prefixed,
coloured, END-only tails), AWS access key ids, AWS secret keys (after a `...secret_access_key` name or
within 160 bytes after a key id), GitHub tokens, `sk-` keys, Stripe, Google, Slack, JWT, GitLab,
Hugging Face, npm. Matching reads *through* colour escape sequences in 9 spellings. A second entry
point (`scanPart`) handles streamed text: it reports how much of the result can never change whatever
bytes follow (`sure`). Helpers tell callers how to cut output without cutting a key in two.
This is the security core of the cluster and its hardest piece.

**Globals.** `pub const marker = "[REDACTED]"; pub var on = true` (AWL_REDACT=off — read elsewhere;
`redact.on` is consulted 56 times repo-wide); `pub const kinds = [_][]const u8{ "private key", "AWS
key", "GitHub token", "API key", "Slack token", "JWT", "access token" };` (index = bit in
`Result.kinds`); `pub const stub_max = 1024`.

**Public API.**
- `pub const Result = struct { len: usize, hits: u32 = 0, kinds: u8 = 0, start: usize = 0, sure: usize
  = 0 };` — `len` new length; `hits` replacements; `kinds` bitmask; `start` where the part to show
  begins in the result (for `Part.from`); `sure` prefix length of the result that is final.
- `pub const Part = struct { open: bool = false, from: usize = 0, near: usize = 0 };` — `open`: more
  text may follow; `from`: the shown text starts at this input offset (earlier bytes are context);
  `near`: up to this offset an AWS secret may count because a key id/name preceded the buffer.
- `pub fn scan(b: []u8) Result` — the finished-text pass.
- `pub fn scanPart(b: []u8, part: Part) Result` — the streaming pass (same replacements plus
  bookkeeping). Property (test "what is sure..."): for any text T and any prefix P of T,
  `scan(T)` starts with `scanPart(P, open).result[0..sure]`.
- `pub fn keyByte(c) bool` — alnum, `_`, `-`, `+`, `/`, `.`, `=`.
- `pub fn find(s, p) ?usize` — first position where literal `p` occurs with colour codes inside it
  ignored.
- `pub fn edge(s) usize` — (0 when off) number of bytes at the END of `s` that may be the first half
  of a key (the trailing run of key bytes with colour codes among/after them, incl. a code cut short);
  capped: if the run has > 1024 key bytes returns 1024.
- `pub fn lead(s) usize` — (0 when off) bytes at the START of `s` that may be the rest of a key or of
  a cut colour code.
- `pub fn keyLike(s) bool` — some run of 20 key bytes.
- `pub fn pemRest(s) usize` — where the remainder of a private key that `s` may start with stops
  (`s.len` if it may continue past `s`).
- `pub fn stub(s, at, buf: []u8) ?struct { line: []const u8, from: usize }` — for dropping text before
  `at` inside a private key: a synthetic `{prefix}(the PEM private-key BEGIN line)AAAAAAAAAAAAAAAAAAAAAAAA
  AAAAAAAA` (32 `A`s, plus `ESC[m` when the plain walk would not reach `at`) line to stand for the
  dropped part so a later scan still recognises the key, and where the kept rest starts. null: `at`
  is in no key (or redaction is off).
- `pub const Keys = struct { s, start, end, pub const mark = "(the PEM private-key BEGIN line)-----END
  PRIVATE KEY-----"; fn in(lo, hi) bool; pub fn cut(k: *Keys, lo: usize, hi: usize) bool; fn find }` —
  iterator over the private keys of a text for a caller that shows it in parts (the read tool's line
  ranges): `cut(lo, hi)` = a key has bytes in `[lo,hi)` and also outside it. `lo` must not decrease
  between calls. `mark` is what callers insert for a left-out key (scan then replaces and counts it).
- `pub fn names(k: u8, out: []u8) []const u8` — `"private key, GitHub token"` for the set bits.

**The pass (`pass(comptime live, b, part)`, redact.zig:49-123) — port statement by statement.**
State: read index `i`, write index `w` (w <= i always; the buffer is compacted in place), `p1`/`p2` =
the two input bytes before `i` (as they were), `near` (secret-key window end after an AWS id =
match end + 160), `maybe` (same for one before the buffer, from `part.near`), `from`, `after`
(position right after a non-colour escape sequence: a word starts there), `dead: [23]usize` (per-shape
"a failed match already read this far" cursors that keep adversarial input like `sk-sk-sk-...`
linear), and for live mode `word_at`, `stop`, `line`, `sure`, `shows`.
Per byte: (live bookkeeping) -> if `esc(c)` (ESC, `\`, `^`): `skip` colour codes (copied through
verbatim, and `p1 = p2 = ' '` so a word starts after them) or note `after` -> if `c == '-'` or inside
a secret window or alphabetic: `start = (i == after) or startsAfter(p2, p1)`; try `pem` (for `-`) or
`match` (if `start`); on a match: `w -= m.back` (END-only key: the key's lines already copied are
taken back), copy `m.keep` bytes (a secret key's name), write the marker, `i = m.end`, count, kind 1
opens a 160-byte secret window -> else copy the byte.
`startsAfter(p2, p1)`: `!word(p1)` or (`p2 == '\\'` and p1 in `n t r`) — so in JSON text
`...\nAKIA...` starts a word.

**Shape table (`toks`, 21 entries; kind index into `kinds`).** prefix, min following bytes, allowed
byte class, extra need:
`AIza` 35 b64url kind 3 · `sk_live_`/`sk_test_`/`rk_live_`/`rk_test_` 20 alnum kind 3 · `glpat-` 20
b64url kind 6 · `hf_` 30 alnum kind 6 · `npm_` 36 alnum kind 6 · `github_pat_` 22 word kind 2 · `sk-`
20 b64url need=stretch (some dash-free run of >= 20 word bytes containing a digit) kind 3 ·
`ghp_ gho_ ghu_ ghs_ ghr_` 36 alnum kind 2 · `xoxa- xoxb- xoxp- xoxo- xoxs- xoxr-` 10 b64url
need=digit kind 4. Plus hand-written: AWS id (`AKIA`/`ASIA` + exactly 16 `[A-Z0-9]`, then not a word
byte) kind 1; JWT (`eyJ`+>=7 b64url, `.eyJ`+>=7, `.`+>=10) kind 5; AWS secret (exactly 40 b64 bytes
with both upper and lower case, followed by none of word/b64/`=`) kind 1, only in a window or after a
name; named secret (`awsNamed`: a word whose letters, `_` dropped, case-folded, END in
`secretaccesskey`, then up to 8 bytes of ` \t"'\:=` containing `=` or `:`, colour codes free, then the
secret; the name is kept) kind 1; PEM kind 0.
Byte classes: `word` = alnum + `_`; `b64url` = word + `-`; `b64` = alnum + `+` `/`; `b64pad` = b64 +
`=`; `upperOrDigit`.
`heads` (28 strings: the 21 prefixes + `AKIA`, `ASIA`, `eyJ`, `-----BEGIN `, `aws_secret`,
`AWS_SECRET`, `SecretAccessKey`) and `first[256]` (bool per first byte) are built at comptime.

**Colour-code layer.** `escs` (9 spellings of ESC, order matters for prefix tests): `\x1b`(raw byte),
`\u001b`, `\u001B`, `\x1b`, `\x1B`, `\033`, `\e`, `\E` (these seven as literal backslash text), `^[`.
`codeLen(s)`: ESC-spelling + `(B` -> len+2; ESC-spelling + `[` + params (`0-9 ; : ?`) + one letter ->
full length; else 0. `skip(s, i)`: skip consecutive codes whose final byte is `m`, `K` or `B` (those
that do not move the cursor). `codeCut(s)`: `s` is a proper prefix of a code. `codeRest(s)`: the tail
of a cut code at the start of `s` (`[32m`, `001b[1;32m`, `;32m`, `(B`). `lit(s, from, p)`: match
literal `p` skipping codes between its bytes. `run(s, from, max, ok)`: count up to `max` bytes of a
class skipping codes; stops at a byte that begins another credential head when it follows a code or is
a `-`; reports `{end, next, n, digit}`. `head(s, i)`, `held(s, ok)` (the trailing run of a class at
the end of `s`), `stretch`.

**PEM layer (the bulk; redact.zig:363-670).** `pemHead` (`-----BEGIN ` ... `PRIVATE KEY-----` within
54 bytes on the same line, codes ignored; so `BEGIN CERTIFICATE`/`PUBLIC KEY` never match),
`pemLine`, `pem(s, i, before) ?Match` (BEGIN: body by two walks — `pemBody`, which understands a
per-line prefix "like" the BEGIN line's prefix [`lineStart`, `lineText`, `like`, `marks`: numbers are
interchangeable, blanks, colour codes and diff/quote marks `+ - < > | :` and `\t` are ignored], header
lines `Proc-Type:`/`DEK-Info:`, JSON `\n`, and stops at prose/another key; and `pemText`, the plain
walk — up to an `-----END ` line (then through its closing `-----`), or, with no END, >= 32 base64
bytes; END with no BEGIN: `pemLines`/`pemUp` take the preceding lines that end in >= 48 base64 bytes
[last one may be shorter] via `back`), `lastHead`, `opens`, `lineOpen`, `toEnd`, `codeAt`, `mayStart`,
`endFrom` (live-mode "this may still become a key" predicates).

**Imports.** `std` only (tests use sys.nowNs). **OS.** none. Env: `AWL_REDACT` (read by another
module into `on`).

**Zig techniques.** `comptime live: bool` parameter (two specialisations of one function — in Blood
one function with a runtime bool is fine); comptime-built tables (`each`, `heads`, `first`) —
write them out as `const` literals; function pointers in a const table (`ok: *const fn (u8) bool`) —
use an enum `Class { Alnum, Word, B64Url, B64, B64Pad, KeyByte, UpperDigit }` + one `match`; `u3`
kinds; in-place overlapping copies (`copyForwards`) on `[]u8` (Blood: `mut b: [u8]` index writes, or
`Bytes.slice_mut`); pervasive saturating `-|`; `while ... : (j += 1) switch` with labelled-free
`break` semantics (in `pemBody`/`pemText` a `break` inside the switch exits the while — keep that);
anonymous struct returns; optional chaining with `orelse return`. Everything is byte-indexed with
manual bounds discipline: Blood traps `bounds_check` where Zig ReleaseSmall would read garbage — a
few places index `s[j - 1]` with j > 0 guaranteed only by context (`pemText` `' '` arm: `s[j-1]` with
j >= from >= 11), and `secretName` indexes `s[s.len-1]` (s non-empty by construction). Port with the
guards made explicit.

**Tests (22).** Each shape; keys right after 11 colour-code spellings x 10 key kinds (comptime
`inline for` product — generate at runtime with loops); a code *inside* a key at every cut position;
codes in an AWS name/value; PEM in colour whole or cut; PEM with 7 line-prefix formats x 2 keys + 9
diff/quote marks; END-only tails and look-alikes; mentioned headers stay; `settled`/`edge` at every
cut; **linear-time test** (2^18 bytes of 15 adversarial patterns must scan in < 2 s and < 24x the
time of 1/8 of the input); Stripe/Google/GitLab/HF/npm; AWS secret rules; edge; lead; settled;
**randomised prefix property** (400 random concatenations of 46 fragments, every prefix; PRNG
`std.Random.DefaultPrng.init(43)` — any PRNG will do in the port); cut-off PEM; plain-walk PEM;
mentioned header never reaches a later END; JSON-escaped text; look-alikes; names.
**The test fixtures are assembled from pieces (`"AK" ++ "IA" ++ ...`) so secret scanners do not flag
the source: keep that in the port** (Blood has no `++`; build with `push` at test time).

**Byte-exact.** `[REDACTED]` (e2e.sh, tui.py — many checks); kind names (used in `[awl withheld 1
credential ...]` notes by another module).

**Size/risk.** ~750 lines of dense byte logic + ~400 lines of tests. **High.** Port mechanically,
function by function in file order, and port all 22 tests first-class: they are the spec. Consider
`pkg/regex` only for the 21 token shapes, not for PEM or the through-colour-code matching (and the
linear-time guarantee and `scanPart` semantics do not fit a regex) — recommendation: no regex at all.

---------------------------------------------------------------------------------------------------

## 18. main.zig (686 lines) — entry point, flags, settings, trust, -p/--bg/--sub drivers

**Purpose.** Process entry: subcommand dispatch (`log`, `sandbox-hold`, `sandbox-exec`, `quota`),
flag parsing, environment-setting validation (exit 2 with an exact message), sandbox/MCP/auth/model
setup in a security-relevant order, the project-trust question, session create/resume, then one of:
`--bg` background agent loop, `-p` one-shot (text / `--output-format json` / `--sub` subagent), or the
TUI REPL. Also the short release panic handler and usage text.

**Globals / constants.**
- `pub const version = build_options.version` (from build.zig.zon `.version`);
  `pub const version_line = version ++ " (" ++ commit[0..min(7, len)] ++ ")"` — commit from
  `-Dcommit=` or `git rev-parse HEAD` at build time, else `unknown`. Blood needs a build-time constant
  source: a generated `version.blood` written by the build script (UNVERIFIED whether Blood has
  build-time env/`@embed`); embed.sh:15-21 checks `awl --version` == `awl <zon version> (<7 hex or
  unknown>)`.
- `pub const panic` / `shortPanic`: release builds print `awl: panic: <msg>\n` to stderr after
  `tui.restore()` and exit **134** (check.sh:70 requires exactly `awl: panic: mmap` on mmap failure).
  Blood traps exit 101 or 1 with its own text (traps.md); **the 134/"awl: panic:" contract needs a
  decision** (see Blockers).
- `pub const std_options`: no segfault handler, no signal stack.
- `about` (5 lines) and `usage` (68 lines): **copy both verbatim from main.zig:37-114** (Zig `\\`
  multiline literals: each line + `\n`; `about` ends with two blank lines; `usage` ends with a
  newline). embed.sh:170-176: `-h` prints `about ++ usage` on stdout exit 0 (`"awl is a coding
  agent"*"usage: awl "*` and contains `AWL_URL`); errors print `usage` on stderr, exit 2, nothing on
  stdout.

**Functions (all private except `main`, `version`, `version_line`).**
- `fn num(comptime name, comptime T, default: T) T` — env var as integer of type T (usize/u32/u64);
  unset -> default; **empty string or non-number -> `die("{name} must be a whole number, not
  \"{s}\"")`**. Overflow of T is also "not a whole number".
- `fn advisorSettings() void` — AWL_ADVISOR, AWL_ADVISOR_CMD, AWL_ADVISOR_URL, AWL_ADVISOR_KEY,
  AWL_ADVISOR_KEY_CMD (a value that is blank after trimming ` \t` counts as unset), AWL_ADVISOR_MAX
  (default 3) into `tools.advisor`; URL without model -> die `AWL_ADVISOR_URL needs AWL_ADVISOR, the
  advisor's model`; unparsable URL -> die `AWL_ADVISOR_URL must look like http://127.0.0.1:12434 or
  https://host/prefix`.
- `fn die(comptime f, a) noreturn` — `ui.err(f, a)`; `summary.write(.error_, 2, session.path,
  &tools.files_changed, version_line)`; `sys.exit(2)`.
- `fn takeArg(arg) []const u8` — copy the argument into a fresh Buf, then **overwrite the original
  argv bytes with zeros** (so the prompt is not visible in `ps`/`/proc/PID/cmdline`, and a model's
  `pkill -f NAME` cannot match awl itself). Blood: `std.os.args()` returns owned copies; scrubbing
  the real argv memory needs FFI access to `argv` — see Blockers.
- `pub fn main(init: std.process.Init.Minimal) u8` — see the sequence below.
- `noinline fn trustProject(root, cwd, flag, ask)`, `noinline fn trustExisting(root, na, ask)`,
  `fn askTrust(root, n, np, na, trust_path) bool` — see "Trust" below. (`noinline` + small frames are
  an RSS optimisation only.)
- `fn background(prompt) u8` — `tools.ask = &agents.bgAsk; agent.steer = &agents.bgSteer;`
  `agent.user(prompt); o = agent.run();` while done and `agents.bgSteer()` yields more text: user +
  run; map outcome to `agents.State` (done->done, cancelled->stopped, deadline->timed_out, else
  failed); `agents.set`, `agents.bgEnded`, `session.close()`; exit 0 / 130 / 1.
- `fn jsonResult(o: agent.Outcome, t0: u64) void` — one line on stdout, byte-exact:
  `{"conversation_id":<session path>,"status":"SUCCESS"|"CANCELLED"|"ERROR","response":<ui.reply>
  [,"error":<text>],"duration_seconds":S.CC,"num_turns":1,"usage":{"input_tokens":N,"output_tokens":N,
  "total_tokens":N}[,"budget":{"limit_tokens":N,"used_tokens":N}]}\n`. `error` only when not done:
  `the step limit was reached (AWL_MAX_STEPS)` | `the run's deadline was reached (AWL_DEADLINE)` |
  `the run's token budget was reached (AWL_BUDGET_TOKENS)` | `summary.lastError()`.
  duration = `ms/1000` `.` `ms%1000/10` zero-padded to 2 digits (centiseconds, truncated). `budget`
  only when `agent.budget_tokens > 0`.
- `noinline fn sandboxGate(json: bool) void` — for plain `-p`: if `sandbox.unlockable()` gives a
  reason -> `ui.err("awl -p stopped before its first request: {s}")`; else if mode is not
  auto/full/plan -> return; else if `sandbox.unusable()` gives a reason -> the long error
  `awl -p stopped before its first request: {s}, so each command would be refused. Ways on
  (docs/safety.md, "Running awl in a benchmark or CI container"): AWL_SANDBOX=off in a throwaway
  container or VM made only for this run (commands run without awl's sandbox), AWL_SANDBOX=docker
  (commands run in a Docker container), or AWL_SANDBOX=on (the run goes on, commands refused)`; else
  return. After an error: `jsonResult(.failed, now)` if json; summary (error, 2); `session.dropView()`;
  exit 2.
- `fn noModel(no_server: bool) noreturn` — `no model server at {host}. {Start a model in Omarchy Local
  AI | Start one}, or say where yours is:\n  export AWL_URL=http://127.0.0.1:8080` (Omarchy wording
  when `/usr/share/omarchy` or `$HOME/.local/share/omarchy` exists) or `the server at {host} answers
  but lists no model{ (is it a model server?) unless last_status == 200}. Load one there, or name
  it:\n  export AWL_MODEL=NAME`.
- `fn slowServer() void` — settle hook: after 1 s of waiting on the model list, write to stderr
  `waiting for the model server at {host} (Ctrl-C stops)\n` (only when stderr is a tty).
- `fn gatewayKey(buf) ?[]const u8` — `$HOME/.local/state/omarchy/local-ai/gateway.key`, trimmed of
  ` \r\n\t`, non-empty.
- `fn notSaved() void` — `session.on_lost` hook: `ui.note("this conversation is not being saved: awl
  cannot write {path or "a session file (no HOME)"} (no permission, or the disk is full); awl log and
  -c will not have it")`.

**`main` sequence (order is load-bearing; comments in the source say why).**
1. `tui.bigBuffersLazy()`; `sys.envp = environ`; argv.
2. Subcommands by `argv[1]`: `log` -> `log.main(argv[2..])`; `sandbox-hold` -> `docker.holdMain()`;
   `sandbox-exec` -> `docker.execMain(argv[2..], envp)`; `quota` -> `quota.main(argv[2..])`.
3. `t_start = nowNs()`. Flags (a flag that takes a value is only recognised when a next argument
   exists; otherwise it falls to the usage error):
   `--version` (prints `awl <version_line>\n`, exit 0, immediately — later flags are not looked at),
   `-p|--print|--prompt V` (via takeArg), `-r|--conversation|--resume V`, `--model V`, `--deadline V`,
   `--budget-tokens V`, `--effort V` (-> `agent.effort`), `--output-format text|json` (other: stderr
   `awl: --output-format takes text or json (stream-json is not supported; AWL_SUMMARY=FILE writes a
   JSON summary of a run)\n`, exit 2), `--dangerously-skip-permissions`, `-c|--continue`, `--full`
   (`tui.start_full`), `--bg`, `--trust`, `--sub` (`tools.subagent = true`), `--idle-rss` (hidden),
   `-h|--help` (stdout about+usage, exit 0); anything else: usage on stderr, exit 2.
4. `-c` with `-r`, or an empty `-p` prompt -> usage, exit 2.
5. `--sub` without `-p`: read all of stdin (up to 1 GiB) as the prompt. `--bg`/json/`--sub` without a
   prompt -> usage, exit 2.
6. `summary.path = AWL_SUMMARY` only for plain `-p` (not bg, not sub).
7. `sys.setupSignals()`; `tools.detect()`; `ui.oneshot = prompt != null`; `ui.json_out = json or
   subagent`; `agents.enabled = no prompt or bg or sub`; `agents.kind = bg|sub|tui`; `ui.color =
   !oneshot and isatty(stdout)`; `ui.no_color = NO_COLOR non-empty`; `look.mono = ui.no_color`;
   `ui.loadTheme()`.
8. cwd = `getcwd` (4096 buffer; "." on failure). `sandbox.setup(agent.projectRoot(cwd))`;
   `mcp.hide()`; `agy.find()`; `quota.load()` — each *after the sandbox* so files the model's commands
   can write are not trusted.
9. URL: `AWL_URL` default `http://127.0.0.1:12434`; the literal `gcp` -> `quota.vertexUrl()` or die
   `AWL_URL=gcp: {quota.setupHint}`; `http.parseUrl` or die `AWL_URL must look like
   http://127.0.0.1:12434 or https://host/prefix`; `http.resolve` or die `cannot resolve {name}
   (checked /etc/hosts and the resolv.conf nameservers)`; `auth.init(url, &key, gatewayKey)` or die
   `no token for {name}: {auth.detail}`.
10. Settings (each bad value: die, exit 2). Table:
    | env | target | rule / message |
    |---|---|---|
    | AWL_THINK_MAX | `llm.think_max = 4 * n` | num usize, default 0 |
    | AWL_MAX_STEPS | `agent.max_steps` | num, default `agent.default_max_steps`; 0 -> `AWL_MAX_STEPS must be at least 1` |
    | AWL_RETRIES | `agent.max_retries` | num u32, default 5 |
    | AWL_RESET_AT | `agent.reset_at` | num u64, default 85; outside 50..95 -> `AWL_RESET_AT must be 50 to 95 (percent of the window)` |
    | AWL_MAX_TOKENS | (validated only) | num u32, default 65536 |
    | AWL_THINK_BUDGET | (validated only) | num u32, default 0 |
    | --deadline / AWL_DEADLINE | `agent.deadline_s` or `agent.deadline_at` | u32 seconds, or `@UNIX_TIME` (non-zero); bad -> `AWL_DEADLINE (--deadline) must be whole seconds or @UNIX_TIME, not "{s}"` |
    | AWL_DEADLINE_WRAP | `agent.deadline_wrap` | num u64 default 80; > 100 -> `AWL_DEADLINE_WRAP must be 0 to 100 (percent)` |
    | (prompt set) | `agent.deadline_from = t_start` | |
    | --budget-tokens / AWL_BUDGET_TOKENS | `agent.budget_tokens` | u32; bad -> `AWL_BUDGET_TOKENS (--budget-tokens) must be a whole number of tokens, not "{s}"` |
    | AWL_METER | `agent.meter_full` | `full` true, `short` ok, else `AWL_METER must be short or full, not "{s}"` |
    | AWL_PRICE | `agent.price` | `agent.parsePrice` or `AWL_PRICE must be three prices in dollars per million tokens, input,cached,output (such as 0.5,0.05,2), not "{s}"` |
    | AWL_TIMEOUT | `http.idle_ms` | num u32 default 600; 0 -> -1; else `min(s, 2_000_000) * 1000` |
    | AWL_DEBUG_KEYS | `tui.keylog_path` | |
    | AWL_THINKING | `agent.thinking = (s != "off")` | |
    | AWL_PLAN | `plan.on = (s == "on")` | |
    | AWL_CHANGES | `undo.changes_on = (s == "on")` | |
    | AWL_REPEAT | `llm.repeat_on = (s != "off")` | |
    | AWL_KEEP_REASONING | `agent.keep_reasoning` | unset or `on` -> max usize; `off` -> 0; else num |
    | AWL_SWITCH_REASONING | `agent.switch_drop` | `keep`/`drop`, else `AWL_SWITCH_REASONING must be keep or drop, not "{s}"` |
    | AWL_THINK_ROWS | `ui.think_rows = min(n, 64)` | only when set |
    | AWL_VIEW | `ui.view` | enum name of `ui.View` (compact, normal, detailed, behind) else `AWL_VIEW must be compact, normal, detailed or behind, not "{s}"`; then `ui.think_view = ui.viewThink(ui.view)` |
    | AWL_THINK_VIEW | `ui.think_view`, `ui.think_chosen = true` | off/peek/full else `AWL_THINK_VIEW must be off, peek or full, not "{s}"` |
    | AWL_FULL | `tui.start_full |= (s == "1")` | |
    | AWL_MODE | `tools.mode` | `tools.parseMode` or `AWL_MODE must be ask (supervised), edits, auto, full or plan`; `--dangerously-skip-permissions` then forces `.auto` |
    | AWL_ADVISOR* | see advisorSettings | |
    | AWL_MCP_TIMEOUT | `mcp.timeout_ms = max(n,1) * 1000` | num u32 default 60 |
    | AWL_CTX | `agent.ctx_limit` if > 0 | num u64 default 0 (after the model is picked) |
    | AWL_RSS | (set: print `peak_rss_kb N\n` on stderr at the end of -p) | peak.sh |
11. `trustProject(root, cwd, trust_flag, ask = no prompt and not idle and stdin and stdout are ttys)`.
12. MCP: plain `-p` in a mode other than full -> `mcp.off_why = "awl -p in a mode other than Full
    access: nobody can approve a call, so no server starts"`; else if not a subagent
    `mcp.load(root)`.
13. `agent.loadPrompt()` -> die with its text if it returns one.
14. `--idle-rss`: `agent.cfg.model = "idle"; agent.init(cwd);` print `{peakRssKb}\n`; exit 0 (no
    network).
15. Pick the model: if stderr is a tty arm the 1 s `slowServer` settle hook; `llm.pickModel(cfg, want,
    &buf)`; `error.Tls` -> die `TLS to {host} failed: {tls.detail}. AWL_CA_FILE=path points at another
    CA bundle.`; Connect/Closed/Timeout -> no server; other errors -> no info. `want == null and no
    info and last_status == 401 and no key` -> die `llm.need_key`. model = want, else the server's,
    else `noModel`. ctx_limit, listed_vision from info; AWL_CTX override.
16. `agent.init(cwd)`; (defer `tools.killJobs()`); `ui.cwd = cwd`; `session.setMeta(model, cwd)`;
    hooks `session.on_start = &agent.sessionStart`, `session.on_lost = &notSaved`.
17. `-c`: `session.list(cwd, &one)`; none -> die `no saved sessions for {cwd}`; `session.pathOf` or
    die `no saved sessions`. Resume: `agents.busyElsewhere(p)` -> die `that session is in use by
    another awl (pid {d}{, a background agent}); open awl and press ← to see it`;
    `agent.resume_(p)`: `error.Busy` -> die `session.busyNote`; other -> die `cannot read session
    {p}`; in the TUI note `resumed {d} message{s} · {title}` (title = `fit.row(agents.titleOf(...),
    160)`); `session.filled > 0` -> note `{d} call(s) had no result (awl was stopped while they ran):
    the model is told they may have run in part`. Else `session.create(session.start_meta)`.
    (defer `session.dropView()`.)
18. `--bg` without a session path -> die `a background agent needs a session file: set HOME or
    XDG_STATE_HOME`.
19. `mcp.start()` (defer `mcp.stop()`).
20. Plain `-p`: if untrusted things were found, stderr `awl: {offText} of this repository not loaded:
    the folder is not trusted (--trust loads them)\n`; then `skills.notes()` to stderr.
21. Prompt expansion: if the prompt has more than one byte and starts with `/`:
    `prompts.expandLine(root, p, &ex, &desc)`; errors die `{first word}: no such skill | SKILL.md is
    1 MiB or more | cannot read its SKILL.md`; a `null` kind means "send as typed".
22. Plain `-p`: `sandboxGate(json)`. `agent.wait_jobs = prompt != null`.
23. `--bg` -> `return background(sent)`.
24. `-p`: (defer `agents.end()`); `agent.user(sent)`; `o = agent.run()`; `tools.stopBgAll()`; json ->
    `jsonResult`; subagent without json -> stdout: done `agent.lastText()`; max_steps `the subagent
    reached its step limit (AWL_MAX_STEPS) before it answered`; deadline / budget: the last text if
    any, else `the subagent stopped at its deadline (AWL_DEADLINE) before it answered` / `the subagent
    stopped at its token budget (AWL_BUDGET_TOKENS) before it answered`; cancelled `the subagent was
    stopped`; failed `summary.lastError()`. rc: done 0, cancelled 130, else 1. `summary.write(status,
    rc, ...)` (max_steps -> step_limit, failed -> error_). AWL_RSS line. return rc.
    **Deferred, in reverse order on every `return` from main: agents.end, mcp.stop, session.dropView,
    tools.killJobs. Not run on `sys.exit` (die, sandboxGate).**
25. TUI: (defer `session.close()`) `return tui.repl()`.

**Trust (`trustProject` / `trustExisting` / `askTrust`).**
- `--trust` -> trusted. Else count the project's AGENTS files (`agent.projectAgentsFiles(root, cwd)`)
  and test for `<root>/.agents/skills` and `<root>/.agents/prompts`; nothing there -> not trusted,
  nothing to do.
- HOME (trailing `/` trimmed) equal to the root -> trusted.
- `sandbox.trustOpen()` (the trust file is writable by the model's commands): if the file exists note
  `{tp} not used: the model's commands can write there, so what it trusts may not be your choice
  (docs/safety.md)` (e2e.sh greps this); else `skills.trustedIn(tp, root)`.
- Not trusted: `n = skills.count(sk)`, `np = prompts.count(pr)`; if anything and `ask`: `askTrust`;
  if still not trusted record `skills.untrusted*`.
- `askTrust`: writes to stdout (byte-exact; tui.py:1643, :4073 match pieces)
  `{clean(root)} has {offText} written by this repository's authors; loaded, they reach the
  model.\nLoad them? y: this time · {a: always for {clean(root)} | a: this time only, a path with a
  line break is not kept} · n: no (Enter) ` (no trailing newline). Reads one `read` of up to 64 bytes
  from stdin (cooked mode), trims; first byte `y`/`Y` -> this run; `a`/`A` -> this run and, when the
  root has no `\r`/`\n` and there is a trust path: `mkdir` of the config dir and of `awl` (0755,
  errors ignored), open the trust file `O_RDWR|O_CREAT|O_APPEND|O_CLOEXEC` 0644, look at the last byte
  (`lseek(END)` + `pread`), append `{"\n" if the file does not end in a newline}{root}\n`; anything
  else -> no.

**Imports actually used.** sys (everything above), http (parseUrl, resolve, idle_ms), llm (think_max,
pickModel, ModelInfo{id, ctx, vision}, last_status, need_key, repeat_on), tools (advisor, files_changed,
subagent, detect, mode, parseMode, killJobs, stopBgAll, ask), ui (note, err, oneshot, json_out, color,
no_color, loadTheme, cwd, reply, view, View, think_view, ThinkView, viewThink, think_chosen,
think_rows), agent (effort, cfg, projectRoot, max_steps, default_max_steps, max_retries, reset_at,
deadline_at/_s/_wrap/_from, budget_tokens, budgetUsed, meter_full, price, parsePrice, thinking,
keep_reasoning, switch_drop, loadPrompt, init, ctx_limit, listed_vision, sessionStart, resume_, user,
run, Outcome{done, max_steps, deadline, budget, cancelled, failed}, lastText, wait_jobs, steer,
tokens_in, tokens_out, projectAgentsFiles), session (path, setMeta, on_start, on_lost, Entry, list,
pathOf, busyNote, filled, create, start_meta, dropView, close), tui (restore, bigBuffersLazy,
start_full, keylog_path, repl), agents (enabled, kind, busyElsewhere, titleOf, end, bgAsk, bgSteer,
State, set, bgEnded), summary (path, write, lastError), auth (init, detail), and lazily log.main,
docker.holdMain/execMain, quota.main/load/vertexUrl/setupHint, look.mono, sandbox.setup/trustOpen/
unlockable/unusable, mcp.hide/timeout_ms/off_why/load/start/stop, agy.find, skills.*, prompts.count/
expandLine, plan.on, undo.changes_on, tls.detail, fit.row.

**Syscalls (direct).** getcwd, mkdirat, lseek, pread (+ sys.*). Files: `/usr/share/omarchy`,
`~/.local/share/omarchy`, `~/.local/state/omarchy/local-ai/gateway.key`, the trust file. Env: all of
the table plus `NO_COLOR`, `HOME`, `AWL_URL`, `AWL_MODEL`, `AWL_SUMMARY`.

**Zig techniques.** `comptime` string concatenation for messages (`name ++ " must be ..."`),
`std.meta.stringToEnum` (write `match` on the bytes), `defer` ordering across early returns,
`noreturn` functions used in expression position (`orelse die(...)`), lazy `@import` to keep startup
RSS low, mutation of argv memory, a `test {}` block that pulls in all 38 modules.
Blood: `pub fn main() -> u8` is the exit status (SKILL.md); `std.os.args()[0]` is the FIRST ARGUMENT,
not the program name (SKILL.md table) — adjust every index (`argv[1] == "log"` becomes `args[0]`).
`die` cannot be `noreturn`-typed in an expression unless Blood has a never type (UNVERIFIED): restructure
as `fails { Die }` propagated to `main`, which prints/exits 2 — this also solves "defers do not run on
exit" (today `die` skips them on purpose only by accident of `exit_group`; nothing important is
deferred before the points where `die` is called except `tools.killJobs`/`mcp.stop` after step 16/19 —
`die` after those points is `cannot read session`, `no saved sessions`, `in use by another awl`,
`a background agent needs...`, unknown skill: running the cleanups there is harmless).

**Tests (1).** Only the aggregator `test { _ = @import(...) }`.

**Byte-exact (suites).** embed.sh: usage/exit codes, `--version`, `AWL_MAX_STEPS must be a whole
number, not "many"`, `AWL_MAX_STEPS must be at least 1`. e2e.sh: `not being saved`, `must be a whole
number`, `output-format takes`, `not loaded: the folder is not trusted`, `no such skill`, `stopped
before its first request`, `no model server at`, `lists no model`, `in use by another awl`,
`resumed `, `had no result`, `conversation_id`, `num_turns`, `limit_tokens`, `AWL_METER must`,
`AWL_PRICE must`, `AWL_SWITCH_REASONING must`. tui.py: `AWL_VIEW must`, the trust question. peak.sh:
`peak_rss_kb`. check.sh: `--idle-rss` prints a number; `awl: panic: mmap` exit 134.
Note `ui.err` output format (the `✗` line, colour, stderr) belongs to the ui cluster.

**Size/risk.** ~550 lines of Blood. Medium: long but linear; depends on every other cluster's
interface, so it is ported last; the risk is in ordering and exact strings.

---------------------------------------------------------------------------------------------------

## 19. Dependency-ordered porting sequence (my modules)

Leaf first; items in one step are independent of each other.

1. **Decisions/probes before any code** (cross-cluster): byte-string type for text; mutable global
   state pattern; hook/function-pointer pattern; Buf representation (heap `Bytes` with cap vs mmap via
   FFI); JSON reading strategy (Cursor vs DOM) and writing (awl's own `escape`); raw fd / poll /
   signalfd / fork-exec availability; build-time version constant; panic/exit-code contract.
2. `sys` (fd I/O, env, time, paths, systemTool, childEnvp; hooks and signals as far as the probes
   allow) and `buf` (Buf + escape/str + the small formatting helpers: dec, hex, hex4, pad2).
3. `width` leaf (new): `cells` (from screen.zig) + `invisible` (from ui.zig) + a strict UTF-8 decoder
   over bytes (`seq_len(first)`, `decode(bytes) -> Option<u32>`); `lex`; `jint` (as `int_of`/`str_of`
   helpers); `redact` (std-only: can start on day one in parallel with step 2 — it needs only byte
   slices).
4. `fit` (needs width, buf); `look` (needs sys.getenv); `summary` (needs sys, buf, JSON read).
5. `wrap` (needs width); `ledger` (needs fit, look, buf); `plan` (needs buf, jint, summary.Ran, JSON);
   `image` text half (mimeOf, add, writeParts, attach, seen*, merge, unmerge, strip, urlBytes — needs
   buf + base64).
6. `skills` (needs sys dir listing + stat, buf.escape, sandbox.userHidden/showSkill — stub both until
   the sandbox cluster lands: `userHidden -> false`, `showSkill -> no-op`); then `prompts` (needs
   skills).
7. `reads` (needs sys stat, a 64-bit hash, session.view_path as a parameter/global, JSON string
   scanning).
8. Process pieces: `image.capture` + `image.clipboard`, `selcopy` (needs agents.Focus), `owl` (needs
   ui colour helpers).
9. `main` (needs everything).

## 20. Cross-module interfaces other clusters need from mine

- **sys**: `fd_t`, stdin/stdout/stderr, `Error`, `check`, `last_errno`, `writeAll`, `show`, `read`,
  `close`, `open(path, flags, mode)`, `z`, `exit`, `nowNs`, `wallSec`, `wallMs`, `isatty`, `termRows`,
  `termCols`, `envp`, `getenv`, `configPath`, `homeConfig`, `childEnvp`, `systemTool`, `readFile`,
  `exists`, `peakRssKb`, `rssKb`, `quickAck`, the hook set (`tick`, `tick_ms`, `maybeTick`, `keyTick`,
  `key_fd`, `event_fd`, `event`, `runEvent`, `eventPoll`, `settle`, `settle_at`, `settleDue`,
  `settleMs`), signals (`sigfd`, `on_quit`, `setupSignals`, `catchQuit`, `winch_fd`, `resized`,
  `watchResize`, `drainResize`, `drainSignals`, `unblockAll`).
- **buf**: `Buf{init, items, extend, add, byte, print, free, full, reset, truncate}` + direct `len`
  set, `cap`, whole-region scratch access; `escape`, `str`.
- **lex**: `Kind`, `State`, `Lang`, `langOf`, `next`, `skip` (diff, ui).
- **jint**: `Int(T).parse`/typed field, `Str`, `empty` (agy, llm, log, session, tools, plan).
- **wrap**: `Wrap{out, start, feed, flush, on}` (ui), `marker`, `Mark` (screen).
- **fit**: `Piece`, `piece`, `spelled`, `escape`, `cols`, `prefix`, `add`, `addRow`, `row`, `plain`
  (agent, dash, diff, ledger, llm, tools, tui, ui).
- **summary**: `path`, `steps`, `Ran`, `ran`, `then_step`, `on`, `noteError`, `lastError`, `call`,
  `Status`, `write` (agent, tools, ui, plan, main).
- **owl**: `h`, `w`, `frames`, `fits`, `print`, `paint` (tui).
- **ledger**: `margin`, `quote`, `measure`, `Part`, `Row`, `row`, `clock`, `secs`, `firstLine`,
  `isSearch`, `matter` (ui).
- **plan**: `on`, `max_steps`, `header_max`, `Step`, `Parsed`, `schema_then`, `parse`, `refused`,
  `strip`, `member` (agent, tools).
- **prompts**: `count`, `load`, `Kind`, `expandLine`, `builtIn`, `split`, `expand`, `list`, `Profile`,
  `ToolDesc`, `profiles`, `pick`, `overrideTool` (agent, tui, main).
- **skills**: `Meta`, `Skill`, `all`, `find`, `parse`, `validName`, `clean`, `notes`,
  `project_trusted`, `untrusted`, `untrusted_prompts`, `untrusted_agents`, `offText`, `trusts`,
  `trustedIn`, `trustPath`, `count`, `add`, `cut` (agent, agents, tools, tui, prompts, main).
- **reads**: `Sig`, `clear`, `sign`, `saw`, `wrote`, `check`, `words`, `begin`, `note` (agent, tools).
- **selcopy**: `max_bytes`, `enabled`, `start`, `stop`, `pollFd`, `busy`, `discard`, `resumed`,
  `expire`, `Got`, `ready`, `done`, `wanted`, `lineCount` (agents, tui).
- **look**: `Role`, `Tint`, `Rgb`, `Depth`, `Style`, `mono`, `depth`, `dark`, `theme`, `contrast`,
  `on`, `chip`, `tinted`, `waiting`, `cursor_row`, `question`, `cursorQuestion`, `take`, `pretend`
  (diff, ledger, tui, ui, main).
- **image**: all constants and functions listed in §16 (agent, mcp, tools, tui).
- **redact**: `marker`, `on`, `kinds`, `Result`, `Part`, `scan`, `scanPart`, `keyByte`, `find`, `edge`,
  `lead`, `keyLike`, `pemRest`, `stub`, `stub_max`, `Keys{mark, cut}`, `names` (agent, agents, dash,
  diff, llm, log, mcp, session, tools, ui).
- **main**: `version` (tui.zig:417 start banner `awl <version> · ...`), `version_line`. The same
  build constants `build_options.version` / `.commit` are read directly by agent.zig:363 (status file
  `"version"`, `"commit"` = first 7 chars), mcp.zig:435 (MCP `clientInfo.version`) and session.zig:44
  (`{"awl":"<version>"` session header); `build_options.no_skills` (agent.zig:264) and `no_todo`
  (tools.zig:415) are build-variant booleans, default false. One shared `awl.build` constants
  namespace serves all of them.

What my modules need from other clusters: `screen.cells`, `ui.invisible`, `ui.{plain, muted, accent,
fg, raw, color, note, err, ...}`, `sandbox.{userHidden, showSkill, execIn, envp, setup, trustOpen,
unlockable, unusable}`, `session.view_path` (+ everything main lists), `agents.{Focus, focus,
setFocus}`, `tools.PathSet` shape (`buf: [64][200]u8, len: [64]u8, n`), `tools.run`/`undoLast`/
`undo.newTurn` (reads tests only).

## 21. The hardest 10 pieces

1. **redact.zig PEM machinery + `scanPart` "sure" bookkeeping** (`pass`, `pemBody`, `pemText`, `pem`,
   `opens`, `endFrom`, `like`/`marks`): ~450 lines of index arithmetic whose spec is the 22 tests,
   including a randomised prefix property and a linear-time bound.
2. **The I/O substrate in sys.zig**: signalfd-polled signals, non-blocking fds exported to foreign
   poll loops, hook callbacks — defines the shape of every wait loop in the other clusters.
3. **Buf semantics**: stable slices while growing, silent truncation at a fixed cap, page release for
   the RSS budget (peak.sh <= 8 MB), direct `len` manipulation, use as scratch arena.
4. **Bytes-not-str everywhere**: arbitrary bytes in text paths vs Blood's UTF-8 `str` with trapping
   slices; hand-written strict UTF-8 decode; `escape`'s U+FFFD repair.
5. **fork/exec with fd plumbing** (`image.capture`, `selcopy.spawn`): own session, PDEATHSIG, filtered
   envp, stdout pipe non-blocking in the parent but blocking in the child, kill + reap, Ctrl-C through
   sigfd.
6. **wrap.zig**: the streaming wrap state machine (hang detection, wide chars, SGR carry-over, byte-
   wise feeding across UTF-8 and escape boundaries) with byte-exact tests at 4 piece sizes.
7. **plan.zig JSON leniency + raw-text member surgery** (`member`, `valueEnd`, string-or-array `then`,
   object-or-string steps, null optionals, unknown-key refusal) without Zig's token-stream hooks.
8. **look.zig**: float contrast search that must reproduce the same RGB values, and the `take`/
   `answer` parser for terminal replies split across reads (incomplete vs not-an-answer).
9. **main.zig ordering and contracts**: security-relevant startup order, ~35 exact error strings,
   exit codes 0/1/2/130/134, argv scrubbing, `die` without defers, the trust question.
10. **reads.zig change detection**: statx signature with ns times and the 20 ms "settled" rule, LRU
    of 64, content hash agreement between streamed and one-shot, the `names` word-boundary matcher.

## 22. Blockers and open questions (nothing here was compiled; each is "needs a probe")

See the list returned with this file; details:
- **Raw syscalls / no libc**: Blood programs link libc via Clang; awl's static no-libc single binary
  is not reproducible as such. Every syscall becomes `std.sys.*` or an `extern service` binding.
  Not tried (task said compiling was optional).
- **signalfd, getdents64, statx, prctl(PDEATHSIG), setsid, pipe2, fork/execve with a custom envp,
  madvise/mmap(NORESERVE), ioctl(TIOCGWINSZ), setsockopt(TCP_QUICKACK)**: grep of `std/` found
  `poll`, `mmap`/`madvise` (private to std.rt), `fork`/`pipe` only in std/test/trap.blood, and
  services `std.sys.{Process, Signals, Poll, Tty, Fs}`; whether they expose what awl needs (a pollable
  signal fd, directory order, inode/ctime, child stdout as a non-blocking fd) is UNVERIFIED.
- **Mutable module globals and stored function pointers**: not documented in the skill references.
- **argv scrubbing** (`takeArg` zeroing the process's argv): `std.os.args()` gives copies.
- **Panic contract**: `awl: panic: <msg>` + exit 134 (check.sh) vs Blood traps (exit 101/1, own
  message); out-of-memory in a heap `Bytes` is a different failure than `mmap` refusal.
- **Build-time version/commit constant** (`awl VERSION (COMMIT)`).
- **`noreturn` in expression position** (`orelse die(...)`) — restructure with `fails`.
- **i128** (reads.Sig times) — absent; use (sec, nsec).
- **Directory listing order** — kernel order today decides which duplicate skill wins and the order
  of /help entries.
