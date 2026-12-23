# blood-sys: Blood's OS interface for the awl port

Probed with `blood 0.0.19 (#5e13f0cd)` on Linux x86-64 (kernel 6.18, glibc; clang 18; musl-gcc present).
Everything shown as code below was compiled with `blood build` and run by me unless marked **UNVERIFIED**.
Probe projects (complete, buildable): `/tmp/claude-0/s/888852506525/scratchpad/probes/sys/p0..p7`.
The full libc binding used in sections 4-9 is also saved as a ready-to-copy file:
`/tmp/claude-0/s/888852506525/scratchpad/port/blood-sys-binding.blood` (namespace `p3`; rename).

## 0. Bottom line

- **Recommended shape:** one local `extern service` (call it `L`) that binds libc functions 1:1, declared in the
  awl package, with `ffi: Ffi { symbols: [...] }` in `package.blood`. It is the direct equivalent of Zig's
  `std.os.linux.*`: raw `i32` fds, raw flags, `fails { std.os.Errno }` gives the errno. Every syscall awl uses
  was reachable this way (list in section 2). No C code is needed except for two optional conveniences
  (a C signal handler, `seccomp()` with a pointer-in-struct); both shown.
- `std.sys.*` services (Fs, Process, Poll, Signals, Tty, Clock, Env, Stdio, Random) work and need no FFI, but they
  are higher level than awl's code: `IoChild` hides its fds (cannot be put in awl's single `poll`), `Signals`
  knows only INT/TERM/HUP/QUIT/USR1/USR2 (no SIGWINCH, no SIGCHLD), resources are `linear` (friction with `?`).
  Use them where convenient (`Env`, `Stdio.eprintln`, `Clock`), not for the process/poll/signal core.
- **Static binary:** `blood build --target x86_64-unknown-linux-musl -o awl` gives a statically linked, stripped
  ELF (hello: 114 KB; the 43-check syscall probe: 198 KB). Default build links glibc dynamically (hello 101 KB).
  Blood always links a libc: "no libc" is not available. With this machine's musl, `statx`, `getdents64`,
  `renameat2`, `close_range` have no wrapper (`ld.lld: error: undefined symbol: statx` ...): bind those through
  `syscall(2)` (shown, verified on both libcs).
- **Runtime at startup:** no threads. `strace` of hello (musl): 20 syscalls total:
  `sigaltstack` + `rt_sigaction` for SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP, SIGABRT (crash trace handlers,
  `SA_RESETHAND|SA_ONSTACK`), 3 `rt_sigprocmask`, then `main`. SIGPIPE/SIGINT/SIGCHLD are left at default.
  Startup time (500 runs): musl static 0.56 ms, glibc dynamic 1.9 ms, reference awl (`--version`) 1.0 ms.
- **fork() without exec is safe**: the process is single-threaded unless you `provide { std.tasks.PoolTasks }`.
  Verified: a forked child ran Blood code (poll, kill, setsid, seccomp filter install, socket) and `_exit`ed.
  Rule: in the child never let a failure propagate (`?`) - it would unwind into the parent's code in the child
  process. Use `?? 0` / `catch` and finish with `L.exit_now(code)` (binds `_exit`).
- **Effects:** every function that (transitively) does a syscall must say `needs { L }`; there is no way around
  it (section 3). Declare one `pub bundle Os = { L, std.sys.SystemStdio, ... }`, write `needs { Os }` on helpers
  and a single `provide { Os } { ... }` in `main`. Verified.
- **No mutable globals** (awl has many `pub var`): top-level `var X`, `static X`, `let X` are all refused with
  `[load] rejected syntax_error: a top-level value is a `const`: `const NAME: u64 = 1``, and assigning to a
  `const` is `[check] rejected invalid_place`. (Interior-mutable consts such as `Atomic` were not tried.) State must be passed
  (`mut` params) or kept on the C side (verified: a `static long` cell in a C shim, section 10). A pure-Blood
  signal handler therefore cannot set a flag; it can `write()` to a fixed fd number, or use signalfd (awl's own
  design: no handler at all), or a C handler.

## 1. Rules of the FFI that cost me a build (exact messages)

| What I wrote | Result | Fix |
|---|---|---|
| `main() needs { std.sys.Stdio, Sys }` with `Sys` my extern service | `[check] rejected service_wiring: cannot provide `p1.Sys`: package does not declare capability `.Unsafe`` | no `needs` on `main`; wrap its body in `provide { std.sys.Host, Sys } { ... }` |
| `fn execve(path: str, argv: Vec<str>, ...)` (std itself does this) | `[check] rejected extern_signature: execve parameter 1: bare `str` and `view str` cannot cross C ABI; use `std.ffi.CStr` (with `c"..."` literals or `CStr.from_bytes` / `CStr.from_str`) ... or `[u8]`` | `path: std.ffi.CStr`; argv as `@ptr argv: [u64]` of `CStr.as_ptr()` values ending in `0` |
| `argv: @ptr [u64]` | `[load] rejected syntax_error: expected an unescaped identifier` | the attribute goes before the name: `@ptr argv: [u64]` |
| a bound C symbol missing from `ffi.symbols` | `error: cannot resolve native inputs for p3.main` (nothing else; `blood check` passes) | add the symbol, or use `symbols: ["*"]` (verified to work) |
| `setsockopt(..., value: i32, len: u32)` | runs, kernel answers `EFAULT` (14): a scalar is passed by value | `mut value: i32` passes `int *` |
| `provide { std.Unsafe } { ... }` inside a helper | `[check] rejected service_wiring: cannot provide `std.Unsafe` outside `std` and the compiler without holding `needs { std.Unsafe }`` | helper says `needs { std.Unsafe }`; `main` wraps the call in `provide { std.Unsafe } { ... }` (works in a package with `ffi`) |
| `provide { L } { ... }` inside a helper with no `needs` | `[check] rejected service_wiring: this call needs `p6.L`, which the enclosing definition does not hold - write `needs { p6.L }` on it, or provide it at the root` | `needs { L }` on the helper |
| calling an `@export` fn (which may `provide`) from Blood | `[check] rejected service_wiring: an `@export` function is a native library root: calling it from Blood would reach capabilities only a root may hold` | no workaround; `needs` is contagious |
| `@c_fn("h", signal_safe: true) fn h(sig: i32) { provide { L } { ... } }` | `[contract] rejected extern_signature: @c_fn("p4_on_signal", signal_safe: true): a signal-safe callback cannot open a `provide`, arena or task scope` | declare `needs { L }` on the handler instead (works) |
| `@repr(C) struct SigAction { handler: std.ffi.CFn<fn(i32)>, ... }` + `std.ffi.CFn.null()` in the user fn | `[lower] unsupported effects (p4:p4.t_blood_handler) at main.blood:51:5` | make the field `u64` and store `std.ffi.CFn.raw(L.on_signal())` (cause not isolated further) |
| a symlink inside the project folder | `error: tmpd/lnk: is a symbolic link, and a load reads only a package's own regular files` | keep test fixtures/temp dirs outside the package directory |
| linear `IoChild` / `SignalWatcher` then `?` | `[access] rejected linear_not_consumed: linear value `c` must be consumed before scope exit` | do the fallible work in a helper taking `mut c`, `let r = try helper(mut c)`, consume (`c.abort()` / `w.close()?`), then `if r is .Err(e) { fail e }` |
| `"echo $FOO"` | `[load] rejected unbound_name: `$FOO` in a string interpolates `FOO`: write `$$` for a literal `$`` | `r"..."` raw string or `$$` |
| `let idle = 0` then `idle < 2`, `idle += 1` | `[check] rejected untyped_literal` | `let idle: u64 = 0` |
| `with_lock(..) { => 42 }` | `untyped_literal: type variable ?0 is still open here; its type came from the callback result type` | `{ () -> u64 => 42 }` |

Marshalling rules that held in every probe:

- `buf: [u8]` / `mut buf: [u8]` cross as `(ptr, size_t)`: exactly `read`/`write`/`getrandom`/`readlinkat`/`getcwd`
  and also `poll(mut fds: [PollFd], timeout)` (ptr + `nfds_t`). A `str` or `"literal"` auto-borrows to `[u8]`:
  `L.write(2, "x\n")` works. Slicing a fixed array works as the argument: `L.read(fd, mut b[total..])`.
- `@ptr name: [T]` crosses as a bare `T *` (no length): `execve` argv/envp.
- `@repr(C) @derive(Copy) struct`: `x: S` is `const S *`, `mut x: S` is `S *` (C writes it). Scalars: `x: i32`
  by value, `mut x: i32` is `int *` (wait4 status, setsockopt/getsockopt value, socklen).
- NULL pointers: declare the parameter `u64` and pass `0` (wait4 rusage, accept4 addr, sendto addr, ppoll mask).
- Variadic C functions: mark the first variadic parameter with `...`: `fn fcntl(fd: i32, cmd: i32, ...arg: i32)`,
  `fn open(path: CStr, flags: i32, ...mode: u32)`, `fn prctl(opt: i32, ...a: u64, b: u64, c: u64, d: u64)`,
  `fn ioctl_x(fd: i32, req: u64, ...mut ws: Winsize)`, `fn syscallN(nr: i64, ...a: i64, b: i64)`. A slice cannot be
  a variadic argument (std says so in `std/os/fd.blood`); a `mut` `@repr(C)` struct and a `CStr` can (verified
  with `syscall(SYS_statx ...)` and `syscall(SYS_getdents64, fd, mut DentBuf, 4096)`).
- The same C symbol may be bound several times under different Blood names and signatures
  (`ioctl_winsize`/`ioctl_termios`, `connect_in`/`connect_un`, `syscall2`/`syscall4`).
- `fails { std.os.Errno }` on an op: a negative result fails with `std.os.Errno { code }` (errno). `EINTR` (4)
  is reported like any other: retry in the wrapper. Without `fails` the raw result comes back.
  `try L.op(..)` gives a `Result`; `L.op(..) ?? dflt` swallows.
- `std.ffi.CStr`: `c"literal"` is static; `std.ffi.CStr.from_str(s)` / `from_bytes(b)` need
  `provide { std.mem.Arena } { ... }` around their use (any function may open an Arena) and fail
  `std.Malformed` on an inner NUL. `c.as_ptr() -> u64`.
- `std.Unsafe` (`std.ffi.MutPtr.from_raw<u64>(addr)`, `.read_at(i)`, `.write_at(i, v)`): works in a package that
  has `ffi`, wired as in the table. Used to read/write `mmap`ed memory (MAP_SHARED between forked processes).
- There is no way to take the address of a Blood slice/array as a number in user code, so a C struct that
  *contains* a pointer (`sock_fprog`, `iovec`, `msghdr`) cannot be built in pure Blood. Use a 5-line C shim
  (`c_sources`), or `mmap` + `std.Unsafe` writes. `writev` alone is available as `std.os.Libc.writev(fd, iov: [[u8]])`.

## 2. Every kernel interface awl uses, and how it maps

From `grep -ohE 'linux\.[a-zA-Z_0-9.]+' /home/user/awl/src/*.zig` (28 files use `linux.*`; `sys.zig` is the thin
layer, `sandbox.zig`/`docker.zig`/`tools.zig`/`mcp.zig` etc. call `linux.*` directly).
Status: **run** = bound in my `L` and executed with the expected result; glibc and musl-static both.

| awl uses | Blood (`L.` = local extern service, section 4) | Status |
|---|---|---|
| read, write, pread, pwrite, lseek, close, dup, dup2 | same names | run |
| writev | **UNVERIFIED** in `L` (needs iovec); `std.os.Libc.writev(fd, [[u8]])` exists in std | not run |
| open, openat (O_CLOEXEC, O_NONBLOCK, O_DIRECTORY, O_CREAT...) | `L.openat(AT_FDCWD, cstr, flags, mode)` | run |
| statx / Statx (mode, size, mtime, ino, S_IF*) | `L.statx_sys(332, dirfd, cstr, flags, mask, mut Statx)` via `syscall` (or libc `statx` on glibc) | run |
| getdents64 / dirent64 | `L.getdents64_sys(217, fd, mut DentBuf, 4096)` via `syscall`; records parsed from bytes (reclen @16 u16, type @18, name @19) | run |
| mkdir, mkdirat, unlink, unlinkat (AT_REMOVEDIR), rmdir, rename, renameat, renameat2, link, symlink, symlinkat, readlink, readlinkat | `mkdirat`, `unlinkat`, `renameat`, `renameat2_sys(316,..)`, `linkat`, `symlinkat`, `readlinkat` | run (rmdir = `unlinkat(.., 512)`: flag path **UNVERIFIED**) |
| access, faccessat (F_OK, X_OK, W_OK, R_OK) | `L.faccessat(AT_FDCWD, cstr, mode, 0)` | run |
| fchmod, fchmodat, ftruncate, fsync | same | run |
| flock | `L.flock(fd, LOCK_EX|LOCK_NB = 2|4)`, unlock 8 | run (2nd fd got EAGAIN 11) |
| fcntl F_GETFL/F_SETFL/F_SETFD/F_DUPFD/F_DUPFD_CLOEXEC | `L.fcntl(fd, cmd, arg)` (3,4,2,0,1030) | run |
| pipe2, socketpair (AF_UNIX SEQPACKET) | `L.pipe2(mut Pipe, flags)`, `L.socketpair(1, 5|CLOEXEC, 0, mut Pipe)` | run |
| fork, execve, wait4 (WNOHANG), waitid (WEXITED|WNOHANG|WNOWAIT), kill, getpid, getppid, exit, exit_group | same; `_exit` as `L.exit_now`; normal exit = `main` returns `u8` | run |
| setsid, setpgid, prctl (PDEATHSIG, DUMPABLE, NO_NEW_PRIVS, CAPBSET_DROP) | same | run (PDEATHSIG, DUMPABLE, NO_NEW_PRIVS run; CAPBSET_DROP **UNVERIFIED**, same call) |
| poll / pollfd (IN, OUT, HUP, ERR, NVAL, PRI) | `L.poll(mut fds: [PollFd], ms)`; also `ppoll` | run |
| sigprocmask, sigemptyset/sigaddset, signalfd / signalfd_siginfo (INT, TERM, QUIT, HUP, WINCH, PIPE) | `L.sigprocmask(how, set, mut old)`, `SigSet { words: [u64;16] }` bit `sig-1` of word 0, `L.signalfd(-1, set, flags)`; siginfo = 128-byte records, signo at byte 0 | run |
| ioctl TIOCGWINSZ, TCGETS, TCSETS/TCSETSW, TIOCOUTQ | `L.ioctl_winsize(fd, 21523, mut Winsize)`, `L.ioctl_termios(fd, 21505/21506/21507, mut Termios)`, `ioctl_int` | winsize+TCGETS+TCSETS run under a pty; TCSETSW, TIOCOUTQ **UNVERIFIED** (same binding) |
| clock_gettime (MONOTONIC, REALTIME), nanosleep / timespec | same | run |
| getrandom | `L.getrandom(mut buf, 0)` | run |
| socket, connect, bind (sockaddr_in, sockaddr_un), setsockopt (TCP_NODELAY, TCP_QUICKACK), getsockopt (SO_ERROR), shutdown, sendto, recvfrom | same; one binding per sockaddr type | run (TCP loopback + unix path socket) |
| AF_VSOCK | constant used only inside the seccomp filter in awl | n/a |
| memfd_create, mmap, munmap, madvise | same; memory access through `std.Unsafe` `MutPtr` | run |
| inotify_init1, inotify_add_watch, inotify_event | same; event parsed from bytes (wd@0, mask@4, len@12, name@16) | run |
| pidfd_open, pidfd_send_signal | `L.syscall2(434, pid, 0)`, `L.syscall4(424, pidfd, sig, 0, 0)` | run |
| close_range | `L.close_range_sys(436, first, last, 0)` | run |
| setns, CLONE_NEW* | `L.setns(fd, nstype)`, `L.unshare(flags)` bound and linked | **UNVERIFIED** at run time (needs namespaces) |
| seccomp(SET_MODE_FILTER) | C shim `awl_seccomp(const struct sock_filter *, size_t)` called with `[SockFilter]` | run (child got EPERM on `socket`) |
| getrlimit, setrlimit, uname, getuid, getgid, getcwd, chdir | same | run |
| linux.errno / E | `fails { std.os.Errno }` -> `e.code`; std has `std.os.ENOENT` etc. | run |

Not used by awl at all (`grep -c 'linux\.\(listen\|accept\|unshare\|epoll\|sigaction\|clone\)'` finds nothing):
epoll, sigaction handlers, clone/threads, unshare/mount/pivot_root (bwrap does those), listen/accept. I ran
listen/accept4/sigaction anyway because the task asked for them.

## 3. Effects: what gets in the way and the pattern that works

- `provide { std.sys.Host }` is roots-only (main/tests) and lazy. `std.sys.Host` does **not** include your
  extern service or `std.os.Libc`.
- An extern service is provided by its own name: `provide { L } { ... }`. Only `main` and `test` blocks can do
  that; a helper must hold `needs { L }` (messages in section 1). Result: `needs` is on (nearly) every awl function.
- A bundle keeps that to one word and may mix the extern service with std layers. Verified in p7:

```blood
pub bundle Os = { L, std.sys.SystemStdio, std.sys.SystemEnv, std.sys.SystemFs, std.sys.Clock.Live }

fn say(s: str) needs { Os } { std.sys.Stdio.eprintln(s) }
fn now_ms() -> u64 needs { Os } { std.sys.Clock.now() / 1000000 }

pub fn main() -> u8 {
    provide { Os } {
        run() catch { std.os.Errno { code } => { say("errno $code"); return 1 } }
        0
    }
}
```

- `main` must have **no** `needs` for things it provides; it returns `u8` = exit status (verified 3 and 7).
- `provide { std.mem.Arena } { ... }` may be opened in any function (needed for `CStr.from_str`).
- `std.Unsafe`: `needs { std.Unsafe }` on the helper + `provide { std.Unsafe } { helper() }` in main.
- Tests: `test "x" { provide { Os } { assert pid_quiet() > 0 } }` runs under `blood test` (verified; a test in a
  package with `ffi` may provide the extern service).
- A `@c_fn(..., signal_safe: true)` callback may declare `needs { L }` but may not `provide`.
- Closures were not probed with `needs` (**UNVERIFIED**).

## 4. The binding (compiled, every op below linked; see status table)

`package.blood`:

```blood
Package {
    name: "awl"
    entry: "awl.main"
    ffi: Ffi { symbols: ["*"] }   // or list each C symbol; a missing one gives "cannot resolve native inputs"
}
```

`sys.blood` as used by probe p3 (glibc and musl static):

```blood
namespace p3

@repr(C) @derive(Copy)
pub struct Timespec { sec: i64, nsec: i64 }
@repr(C) @derive(Copy)
pub struct Pipe { r: i32, w: i32 }
@repr(C) @derive(Copy)
pub struct PollFd { fd: i32, events: i16, revents: i16 }
@repr(C) @derive(Copy)
pub struct SigSet { words: [u64; 16] }
@repr(C) @derive(Copy)
pub struct Winsize { row: u16, col: u16, xpixel: u16, ypixel: u16 }
/// Linux kernel/glibc struct termios: 60 bytes.
@repr(C) @derive(Copy)
pub struct Termios { iflag: u32, oflag: u32, cflag: u32, lflag: u32, line: u8, cc: [u8; 32], ispeed: u32, ospeed: u32 }
/// struct statx: 256 bytes.
@repr(C) @derive(Copy)
pub struct Statx {
    mask: u32, blksize: u32, attributes: u64, nlink: u32, uid: u32, gid: u32, mode: u16, pad1: u16,
    ino: u64, size: u64, blocks: u64, attributes_mask: u64,
    atime_sec: i64, atime_nsec: u32, atime_pad: i32,
    btime_sec: i64, btime_nsec: u32, btime_pad: i32,
    ctime_sec: i64, ctime_nsec: u32, ctime_pad: i32,
    mtime_sec: i64, mtime_nsec: u32, mtime_pad: i32,
    rdev_major: u32, rdev_minor: u32, dev_major: u32, dev_minor: u32,
    spare: [u64; 14],
}
@repr(C) @derive(Copy)
pub struct SockAddrIn { family: u16, port_be: u16, addr: [u8; 4], zero: [u8; 8] }
@repr(C) @derive(Copy)
pub struct SockAddrUn { family: u16, path: [u8; 108] }
@repr(C) @derive(Copy)
pub struct Rlimit { cur: u64, max: u64 }
@repr(C) @derive(Copy)
pub struct Utsname { sysname: [u8; 65], nodename: [u8; 65], release: [u8; 65], version: [u8; 65], machine: [u8; 65], domain: [u8; 65] }
/// Linux x86-64/arm64 glibc struct sigaction: handler, mask (128 B), flags, restorer.
@repr(C) @derive(Copy)
pub struct SigAction { handler: u64, mask: [u64; 16], flags: i32, pad: i32, restorer: u64 }

pub extern service L {
    fn getpid() -> i32 = "getpid";
    fn getppid() -> i32 = "getppid";
    fn getuid() -> u32 = "getuid";
    fn getgid() -> u32 = "getgid";
    fn pipe2(mut p: Pipe, flags: i32) -> i32 fails { std.os.Errno } = "pipe2";
    fn fork() -> i32 fails { std.os.Errno } = "fork";
    fn dup(a: i32) -> i32 fails { std.os.Errno } = "dup";
    fn dup2(a: i32, b: i32) -> i32 fails { std.os.Errno } = "dup2";
    fn close(fd: i32) -> i32 = "close";
    fn execve(path: std.ffi.CStr, @ptr argv: [u64], @ptr envp: [u64]) -> i32 fails { std.os.Errno } = "execve";
    fn wait4(pid: i32, mut status: i32, options: i32, rusage: u64) -> i32 fails { std.os.Errno } = "wait4";
    fn kill(pid: i32, sig: i32) -> i32 fails { std.os.Errno } = "kill";
    fn raise(sig: i32) -> i32 = "raise";
    fn poll(mut fds: [PollFd], timeout_ms: i32) -> i32 fails { std.os.Errno } = "poll";
    fn read(fd: i32, mut buf: [u8]) -> i64 fails { std.os.Errno } = "read";
    fn write(fd: i32, buf: [u8]) -> i64 fails { std.os.Errno } = "write";
    fn pread(fd: i32, mut buf: [u8], off: i64) -> i64 fails { std.os.Errno } = "pread";
    fn pwrite(fd: i32, buf: [u8], off: i64) -> i64 fails { std.os.Errno } = "pwrite";
    fn lseek(fd: i32, off: i64, whence: i32) -> i64 fails { std.os.Errno } = "lseek";
    fn ftruncate(fd: i32, len: i64) -> i32 fails { std.os.Errno } = "ftruncate";
    fn fsync(fd: i32) -> i32 fails { std.os.Errno } = "fsync";
    fn setpgid(pid: i32, pgid: i32) -> i32 = "setpgid";
    fn setsid() -> i32 = "setsid";
    fn exit_now(code: i32) = "_exit";
    fn fcntl(fd: i32, cmd: i32, ...arg: i32) -> i32 fails { std.os.Errno } = "fcntl";
    fn sigprocmask(how: i32, set: SigSet, mut old: SigSet) -> i32 = "sigprocmask";
    fn signalfd(fd: i32, mask: SigSet, flags: i32) -> i32 fails { std.os.Errno } = "signalfd";
    fn sigaction(sig: i32, act: SigAction, mut old: SigAction) -> i32 fails { std.os.Errno } = "sigaction";
    fn clock_gettime(clk: i32, mut ts: Timespec) -> i32 = "clock_gettime";
    fn nanosleep(req: Timespec, mut rem: Timespec) -> i32 = "nanosleep";
    fn prctl(opt: i32, ...a: u64, b: u64, c: u64, d: u64) -> i32 fails { std.os.Errno } = "prctl";
    fn open(path: std.ffi.CStr, flags: i32, ...mode: u32) -> i32 fails { std.os.Errno } = "open";
    fn openat(dirfd: i32, path: std.ffi.CStr, flags: i32, ...mode: u32) -> i32 fails { std.os.Errno } = "openat";
    fn statx_sys(nr: i64, ...dirfd: i64, path: std.ffi.CStr, flags: i64, mask: i64, mut stx: Statx) -> i64 fails { std.os.Errno } = "syscall";
    fn getdents64_sys(nr: i64, ...fd: i64, mut buf: DentBuf, count: u64) -> i64 fails { std.os.Errno } = "syscall";
    fn mkdirat(dirfd: i32, path: std.ffi.CStr, mode: u32) -> i32 fails { std.os.Errno } = "mkdirat";
    fn unlinkat(dirfd: i32, path: std.ffi.CStr, flags: i32) -> i32 fails { std.os.Errno } = "unlinkat";
    fn renameat(od: i32, old: std.ffi.CStr, nd: i32, new: std.ffi.CStr) -> i32 fails { std.os.Errno } = "renameat";
    fn renameat2_sys(nr: i64, ...od: i64, old: std.ffi.CStr, nd: i64, new: std.ffi.CStr, flags: i64) -> i64 fails { std.os.Errno } = "syscall";
    fn readlinkat(dirfd: i32, path: std.ffi.CStr, mut buf: [u8]) -> i64 fails { std.os.Errno } = "readlinkat";
    fn symlinkat(target: std.ffi.CStr, nd: i32, link: std.ffi.CStr) -> i32 fails { std.os.Errno } = "symlinkat";
    fn linkat(od: i32, old: std.ffi.CStr, nd: i32, new: std.ffi.CStr, flags: i32) -> i32 fails { std.os.Errno } = "linkat";
    fn faccessat(dirfd: i32, path: std.ffi.CStr, mode: i32, flags: i32) -> i32 fails { std.os.Errno } = "faccessat";
    fn fchmod(fd: i32, mode: u32) -> i32 fails { std.os.Errno } = "fchmod";
    fn fchmodat(dirfd: i32, path: std.ffi.CStr, mode: u32, flags: i32) -> i32 fails { std.os.Errno } = "fchmodat";
    fn chdir(path: std.ffi.CStr) -> i32 fails { std.os.Errno } = "chdir";
    fn getcwd(mut buf: [u8]) -> u64 = "getcwd";
    fn flock(fd: i32, op: i32) -> i32 fails { std.os.Errno } = "flock";
    fn ioctl_winsize(fd: i32, req: u64, ...mut ws: Winsize) -> i32 fails { std.os.Errno } = "ioctl";
    fn ioctl_termios(fd: i32, req: u64, ...mut t: Termios) -> i32 fails { std.os.Errno } = "ioctl";
    fn ioctl_int(fd: i32, req: u64, ...mut v: i32) -> i32 fails { std.os.Errno } = "ioctl";
    fn socket(domain: i32, ty: i32, proto: i32) -> i32 fails { std.os.Errno } = "socket";
    fn connect_in(fd: i32, addr: SockAddrIn, len: u32) -> i32 fails { std.os.Errno } = "connect";
    fn connect_un(fd: i32, addr: SockAddrUn, len: u32) -> i32 fails { std.os.Errno } = "connect";
    fn bind_in(fd: i32, addr: SockAddrIn, len: u32) -> i32 fails { std.os.Errno } = "bind";
    fn bind_un(fd: i32, addr: SockAddrUn, len: u32) -> i32 fails { std.os.Errno } = "bind";
    fn listen(fd: i32, backlog: i32) -> i32 fails { std.os.Errno } = "listen";
    fn accept4(fd: i32, addr: u64, len: u64, flags: i32) -> i32 fails { std.os.Errno } = "accept4";
    fn setsockopt_int(fd: i32, level: i32, name: i32, mut value: i32, len: u32) -> i32 fails { std.os.Errno } = "setsockopt";
    fn getsockopt_int(fd: i32, level: i32, name: i32, mut value: i32, mut len: u32) -> i32 fails { std.os.Errno } = "getsockopt";
    fn getsockname_in(fd: i32, mut addr: SockAddrIn, mut len: u32) -> i32 fails { std.os.Errno } = "getsockname";
    fn shutdown(fd: i32, how: i32) -> i32 fails { std.os.Errno } = "shutdown";
    fn socketpair(domain: i32, ty: i32, proto: i32, mut sv: Pipe) -> i32 fails { std.os.Errno } = "socketpair";
    fn sendto(fd: i32, buf: [u8], flags: i32, addr: u64, len: u32) -> i64 fails { std.os.Errno } = "sendto";
    fn recvfrom(fd: i32, mut buf: [u8], flags: i32, addr: u64, len: u64) -> i64 fails { std.os.Errno } = "recvfrom";
    fn memfd_create(name: std.ffi.CStr, flags: u32) -> i32 fails { std.os.Errno } = "memfd_create";
    fn mmap(addr: u64, len: u64, prot: i32, flags: i32, fd: i32, off: i64) -> u64 = "mmap";
    fn munmap(addr: u64, len: u64) -> i32 = "munmap";
    fn madvise(addr: u64, len: u64, advice: i32) -> i32 = "madvise";
    fn inotify_init1(flags: i32) -> i32 fails { std.os.Errno } = "inotify_init1";
    fn inotify_add_watch(fd: i32, path: std.ffi.CStr, mask: u32) -> i32 fails { std.os.Errno } = "inotify_add_watch";
    fn getrlimit(res: i32, mut r: Rlimit) -> i32 fails { std.os.Errno } = "getrlimit";
    fn setrlimit(res: i32, r: Rlimit) -> i32 fails { std.os.Errno } = "setrlimit";
    fn uname(mut u: Utsname) -> i32 = "uname";
    fn getrandom(mut buf: [u8], flags: u32) -> i64 fails { std.os.Errno } = "getrandom";
    fn close_range_sys(nr: i64, ...first: i64, last: i64, flags: i64) -> i64 fails { std.os.Errno } = "syscall";
    fn setns(fd: i32, nstype: i32) -> i32 fails { std.os.Errno } = "setns";
    fn unshare(flags: i32) -> i32 fails { std.os.Errno } = "unshare";
    fn syscall2(nr: i64, ...a: i64, b: i64) -> i64 fails { std.os.Errno } = "syscall";
    fn syscall4(nr: i64, ...a: i64, b: i64, c: i64, d: i64) -> i64 fails { std.os.Errno } = "syscall";
    fn errno_ptr() -> u64 = "__errno_location";
    fn waitid(idtype: i32, id: u32, mut info: SigInfo, options: i32) -> i32 fails { std.os.Errno } = "waitid";
    fn ppoll(mut fds: [PollFd], timeout: Timespec, sigmask: u64) -> i32 fails { std.os.Errno } = "ppoll";
}

/// siginfo_t: 128 bytes; for SIGCHLD/waitid: signo@0, errno@4, code@8, pid@16, uid@20, status@24.
@repr(C) @derive(Copy)
pub struct SigInfo { signo: i32, errno_: i32, code: i32, pad0: i32, pid: i32, uid: u32, status: i32, pad: [u32; 25] }

@repr(C)
pub struct DentBuf { b: [u8; 4096] }
```

Linux constants used (x86-64): `AT_FDCWD -100`, `O_WRONLY 1`, `O_RDWR 2`, `O_CREAT 64`, `O_EXCL 128`, `O_TRUNC 512`,
`O_APPEND 1024`, `O_NONBLOCK 2048`, `O_DIRECTORY 65536`, `O_CLOEXEC 524288` (same value for `SOCK_CLOEXEC`,
`SFD_CLOEXEC`, `IN_CLOEXEC`), `AT_SYMLINK_NOFOLLOW 256`, `AT_REMOVEDIR 512`, `POLLIN 1`, `POLLOUT 4`, `POLLERR 8`,
`POLLHUP 16`, `SIG_BLOCK 0`, `SIG_UNBLOCK 1`, `SIG_SETMASK 2`, `F_GETFD 1`, `F_SETFD 2`, `F_GETFL 3`, `F_SETFL 4`,
`F_DUPFD_CLOEXEC 1030`, `TIOCGWINSZ 21523`, `TCGETS 21505`, `TCSETS 21506`, `PR_SET_PDEATHSIG 1`,
`PR_SET_DUMPABLE 4`, syscall numbers x86-64: statx 332, getdents64 217, renameat2 316, pidfd_open 434,
pidfd_send_signal 424, close_range 436 (aarch64 differs: 291, 61, 276, 434, 424, 436).

## 5. Must-have 1: spawn with argv+env, three pipes, incremental read, timeout, kill the group, exit status

Probe p2 (binding there used the same ops). `spawn`:

```blood
pub struct Child { pid: i32, out: i32, err: i32, inp: i32 }

pub fn spawn(path: str, argv: Vec<str>, envp: Vec<str>) -> Child needs { L } fails { std.os.Errno } {
    let pin = Pipe { r: -1, w: -1 }
    let pout = Pipe { r: -1, w: -1 }
    let perr = Pipe { r: -1, w: -1 }
    let _ = L.pipe2(mut pin, O_CLOEXEC)?
    let _ = L.pipe2(mut pout, O_CLOEXEC)?
    let _ = L.pipe2(mut perr, O_CLOEXEC)?
    provide { std.mem.Arena } {
    let cpath = std.ffi.CStr.from_str(path) ?? c"/bin/false"
    let av: Vec<u64> = []
    for a in argv { av.push((std.ffi.CStr.from_str(a) ?? c"").as_ptr()) }
    av.push(0)
    let ev: Vec<u64> = []
    for a in envp { ev.push((std.ffi.CStr.from_str(a) ?? c"").as_ptr()) }
    ev.push(0)
    let pid = L.fork()?
    if pid == 0 {
        let _ = L.setpgid(0, 0)
        let _ = L.prctl(1, 9, 0, 0, 0)
        let empty = SigSet { words: [0; 16] }
        let old = SigSet { words: [0; 16] }
        let _ = L.sigprocmask(2, empty, mut old)
        let _ = L.dup2(pin.r, 0)
        let _ = L.dup2(pout.w, 1)
        let _ = L.dup2(perr.w, 2)
        let _ = L.execve(cpath, av, ev)
        L.exit_now(127)
    }
    let _ = L.setpgid(pid, pid)
    let _ = L.close(pin.r)
    let _ = L.close(pout.w)
    let _ = L.close(perr.w)
    Child { pid, out: pout.r, err: perr.r, inp: pin.w }
    }
}
```

Driver (poll both pipes with a deadline, kill `-pgid`, decode status):

```blood
pub fn main() -> u8 {
  provide { std.sys.Host, L } {
    try {
        let argv: Vec<str> = ["sh", "-c", r"echo start $FOO; read x; echo got $x; echo err >&2; sleep 1; echo mid; sleep 30 & sleep 30; echo never"]
        let envp: Vec<str> = ["FOO=bar", "PATH=/usr/bin:/bin"]
        let c = spawn("/bin/sh", argv, envp)?
        let _ = L.write(c.inp, "hello\n")?
        let _ = L.close(c.inp)
        let t0 = now_ms()
        let deadline = t0 + 2500
        let buf: [u8; 4096] = [0; 4096]
        let open_out = true
        let open_err = true
        let timed_out = false
        while open_out || open_err {
            let now = now_ms()
            if now >= deadline {
                timed_out = true
                break
            }
            let fds: [PollFd; 2] = [PollFd { fd: if open_out { c.out } else { -1 }, events: POLLIN, revents: 0 }, PollFd { fd: if open_err { c.err } else { -1 }, events: POLLIN, revents: 0 }]
            let n = L.poll(mut fds, (deadline - now).to_i32())?
            if n == 0 { continue }
            if fds[0].revents != 0 {
                let r = L.read(c.out, mut buf)?
                if r == 0 { open_out = false } else {
                    let s = std.text.from_utf8_lossy(buf[0..r.to_u64()])
                    std.sys.Stdio.eprintln("[${now_ms() - t0}ms] out: ${s.trim()}")
                }
            }
            if fds[1].revents != 0 {
                let r = L.read(c.err, mut buf)?
                if r == 0 { open_err = false } else {
                    let s = std.text.from_utf8_lossy(buf[0..r.to_u64()])
                    std.sys.Stdio.eprintln("[${now_ms() - t0}ms] err: ${s.trim()}")
                }
            }
        }
        if timed_out {
            std.sys.Stdio.eprintln("timeout -> kill pgid ${c.pid}")
            let _ = L.kill(0 - c.pid, 9)
        }
        let status: i32 = 0
        let w = L.wait4(c.pid, mut status, 0, 0)?
        let sig = status & 127
        let code = (status >> 8) & 255
        std.sys.Stdio.eprintln("waited=$w status=$status sig=$sig code=$code elapsed=${now_ms() - t0}ms")
        0
    } catch {
        std.os.Errno { code } => { std.sys.Stdio.eprintln("errno $code"); 1 }
    }
  }
}
```

Output:

```
[4ms] out: start bar
got hello
[4ms] err: err
[1007ms] out: mid
timeout -> kill pgid 11154
waited=11154 status=9 sig=9 code=0 elapsed=2502ms
```

(`sleep 30 &` in the child's group was killed too: `pgrep 'sleep 30'` empty afterwards.) Status decode:
`sig = status & 127`, `code = (status >> 8) & 255`.

Building envp from the real environment, dropping `AWL_*` (awl's `childEnvp`), verified in p7:

```blood
let vars = std.os.environ_bytes()            // Vec<std.bytes.Bytes> of "KEY=VALUE", needs { std.sys.Env }
provide { std.mem.Arena } {
    let envp: Vec<u64> = []
    for v in vars {
        if v.view_of().starts_with("AWL_") { continue }
        let c = std.ffi.CStr.from_bytes(v.view_of()) catch { std.Malformed { .. } => continue }
        envp.push(c.as_ptr())
    }
    envp.push(c"EXTRA=1".as_ptr())
    envp.push(0)
    let argv: [u64; 2] = [c"env".as_ptr(), 0]
    let pid = L.fork()?
    if pid == 0 {
        let _ = L.dup2(o.w, 1) ?? 0
        let _ = L.execve(c"/usr/bin/env", argv, envp) ?? 0
        L.exit_now(127)
    }
    ...
}
```

Result: `child env: lines=206 has_AWL=false has_KEEP=true has_EXTRA=true parent_nvars=206`.
The CStr pointers live as long as the Arena block: fork+exec inside it.

std alternative (no FFI), verified in p5: `std.sys.spawn_io(cmd, std.sys.SpawnOptions.piped())` with
`cmd.env = .Some(["FOO=bar", "PATH=/usr/bin:/bin"])`, `c.write_all`, `c.close_stdin()`,
`c.read_stdout_within(mut bytes, timeout_ns)` (fails `IoKind.TimedOut`), `c.abort()` (kills the group; own_group
is on in `piped()`), `std.sys.Process.run_status(cmd) -> Output { status: Exit.Code/Signal, stdout, stderr }`.
It uses `posix_spawn` (clone3 CLONE_VFORK) and an internal epoll. Limits: one stream per call, fds are private
(`IoChild` has no fd accessor), `IoChild` is linear.

## 6. Must-have 2: one poll over stdin + child pipe + socket, with timeout, one thread

Probe p7 (complete file, includes the bundle):

```blood
namespace p7

@repr(C) @derive(Copy)
pub struct Pipe { r: i32, w: i32 }
@repr(C) @derive(Copy)
pub struct PollFd { fd: i32, events: i16, revents: i16 }
@repr(C) @derive(Copy)
pub struct SockAddrIn { family: u16, port_be: u16, addr: [u8; 4], zero: [u8; 8] }
@repr(C) @derive(Copy)
pub struct Timespec { sec: i64, nsec: i64 }

pub extern service L {
    fn pipe2(mut p: Pipe, flags: i32) -> i32 fails { std.os.Errno } = "pipe2";
    fn fork() -> i32 fails { std.os.Errno } = "fork";
    fn dup2(a: i32, b: i32) -> i32 fails { std.os.Errno } = "dup2";
    fn close(fd: i32) -> i32 = "close";
    fn execve(path: std.ffi.CStr, @ptr argv: [u64], @ptr envp: [u64]) -> i32 fails { std.os.Errno } = "execve";
    fn wait4(pid: i32, mut status: i32, options: i32, rusage: u64) -> i32 fails { std.os.Errno } = "wait4";
    fn poll(mut fds: [PollFd], timeout_ms: i32) -> i32 fails { std.os.Errno } = "poll";
    fn read(fd: i32, mut buf: [u8]) -> i64 fails { std.os.Errno } = "read";
    fn write(fd: i32, buf: [u8]) -> i64 fails { std.os.Errno } = "write";
    fn exit_now(code: i32) = "_exit";
    fn socket(domain: i32, ty: i32, proto: i32) -> i32 fails { std.os.Errno } = "socket";
    fn connect_in(fd: i32, addr: SockAddrIn, len: u32) -> i32 fails { std.os.Errno } = "connect";
    fn bind_in(fd: i32, addr: SockAddrIn, len: u32) -> i32 fails { std.os.Errno } = "bind";
    fn listen(fd: i32, backlog: i32) -> i32 fails { std.os.Errno } = "listen";
    fn accept4(fd: i32, addr: u64, len: u64, flags: i32) -> i32 fails { std.os.Errno } = "accept4";
    fn getsockname_in(fd: i32, mut addr: SockAddrIn, mut len: u32) -> i32 fails { std.os.Errno } = "getsockname";
    fn clock_gettime(clk: i32, mut ts: Timespec) -> i32 = "clock_gettime";
}

/// One name for everything the program reaches: `needs { Os }` on helpers, `provide { Os }` in main.
pub bundle Os = { L, std.sys.SystemStdio, std.sys.SystemEnv, std.sys.SystemFs, std.sys.Clock.Live }

fn say(s: str) needs { Os } { std.sys.Stdio.eprintln(s) }

fn now_ms() -> u64 needs { Os } { std.sys.Clock.now() / 1000000 }

fn run() needs { Os } fails { std.os.Errno } {
    let o = Pipe { r: -1, w: -1 }
    let _ = L.pipe2(mut o, 524288)?
    let argv: [u64; 4] = [c"sh".as_ptr(), c"-c".as_ptr(), c"sleep 0.3; echo child-1; sleep 0.3; echo child-2".as_ptr(), 0]
    let envp: [u64; 2] = [c"PATH=/usr/bin:/bin".as_ptr(), 0]
    let pid = L.fork()?
    if pid == 0 {
        let _ = L.dup2(o.w, 1) ?? 0
        let _ = L.execve(c"/bin/sh", argv, envp) ?? 0
        L.exit_now(127)
    }
    let _ = L.close(o.w)
    let ls = L.socket(2, 1 | 524288, 0)?
    let addr = SockAddrIn { family: 2, port_be: 0, addr: [127, 0, 0, 1], zero: [0; 8] }
    let _ = L.bind_in(ls, addr, 16)?
    let _ = L.listen(ls, 8)?
    let alen: u32 = 16
    let _ = L.getsockname_in(ls, mut addr, mut alen)?
    let c = L.socket(2, 1 | 524288, 0)?
    let _ = L.connect_in(c, addr, 16)?
    let peer = L.accept4(ls, 0, 0, 524288)?
    let t0 = now_ms()
    let fds: [PollFd; 3] = [PollFd { fd: 0, events: 1, revents: 0 }, PollFd { fd: o.r, events: 1, revents: 0 }, PollFd { fd: c, events: 1, revents: 0 }]
    let buf: [u8; 256] = [0; 256]
    let sent = false
    let idle: u64 = 0
    while idle < 2 {
        for i in 0..3 { fds[i].revents = 0 }
        let n = L.poll(mut fds, 250) catch { std.os.Errno { code } => if code == 4 { continue } else { fail std.os.Errno { code } } }
        if n == 0 {
            say("[${now_ms() - t0}ms] poll timeout (250ms)")
            if !sent { let _ = L.write(peer, "socket-data")?; sent = true }
            if fds[0].fd < 0 && fds[1].fd < 0 { idle += 1 }
            continue
        }
        for i in 0..3 {
            if fds[i].revents == 0 { continue }
            let r = L.read(fds[i].fd, mut buf)?
            let who = if i == 0 { "stdin" } else if i == 1 { "child" } else { "socket" }
            if r == 0 { say("[${now_ms() - t0}ms] $who EOF"); fds[i].fd = -1 } else {
                say("[${now_ms() - t0}ms] $who: ${std.text.from_utf8_lossy(buf[0..r.to_u64()]).trim()}")
            }
        }
    }
    let st: i32 = 0
    let _ = L.wait4(pid, mut st, 0, 0)?
    say("child status=$st HOME=${std.sys.Env.var("HOME") ?? "?"}")
}

fn child_env() needs { Os } fails { std.os.Errno } {
    let o = Pipe { r: -1, w: -1 }
    let _ = L.pipe2(mut o, 524288)?
    let vars = std.os.environ_bytes()
    provide { std.mem.Arena } {
        let envp: Vec<u64> = []
        for v in vars {
            if v.view_of().starts_with("AWL_") { continue }
            let c = std.ffi.CStr.from_bytes(v.view_of()) catch { std.Malformed { .. } => continue }
            envp.push(c.as_ptr())
        }
        envp.push(c"EXTRA=1".as_ptr())
        envp.push(0)
        let argv: [u64; 2] = [c"env".as_ptr(), 0]
        let pid = L.fork()?
        if pid == 0 {
            let _ = L.dup2(o.w, 1) ?? 0
            let _ = L.execve(c"/usr/bin/env", argv, envp) ?? 0
            L.exit_now(127)
        }
        let _ = L.close(o.w)
        let out = std.bytes.Bytes.new()
        let buf: [u8; 4096] = [0; 4096]
        loop {
            let n = L.read(o.r, mut buf)?
            if n == 0 { break }
            out.push_bytes(buf[0..n.to_u64()])
        }
        let st: i32 = 0
        let _ = L.wait4(pid, mut st, 0, 0)?
        let text = std.text.from_utf8_lossy(out.view_of())
        say("child env: lines=${text.lines().len()} has_AWL=${text.contains("AWL_SECRET")} has_KEEP=${text.contains("KEEP_ME=yes")} has_EXTRA=${text.contains("EXTRA=1")} parent_nvars=${vars.len()}")
    }
    say("arg0=${(std.sys.Env.arg0_bytes() ?? std.bytes.Bytes.new()).to_str() ?? "?"} args=${std.os.args().len()}")
}

pub fn main() -> u8 {
    provide { Os } {
        child_env() catch { std.os.Errno { code } => { say("errno $code"); return 1 } }
        run() catch { std.os.Errno { code } => { say("errno $code"); return 1 } }
        0
    }
}
```

Run as `(sleep 0.1; echo typed-line; sleep 0.45) | ./p7bin`:

```
[107ms] stdin: typed-line
[308ms] child: child-1
[558ms] poll timeout (250ms)
[558ms] socket: socket-data
[559ms] stdin EOF
[612ms] child: child-2
[612ms] child EOF
[862ms] poll timeout (250ms)
[1113ms] poll timeout (250ms)
child status=0 HOME=/root
```

`fd = -1` entries are skipped by poll (awl's `eventPoll` trick) - works. std alternative: `std.sys.Poll`
(`open`, `register(mut p, fd: i32, Token { raw }, Interest.of(.Readable))`, `wait(mut p, mut evs, .Some(ns))`,
`close(mut p)`) takes raw `i32` fds, is epoll-backed; verified in p5 with fd 0 and a signalfd.

## 7. Must-have 3: signals

**(a) signalfd, as awl does today (no handler).** Verified:

```blood
fn t_signalfd() needs { L } fails { std.os.Errno } {
    // block SIGINT(2) + SIGWINCH(28) + SIGPIPE(13), read INT/WINCH from a signalfd
    let set = SigSet { words: [0; 16] }
    set.words[0] = (1u64 << 1) | (1u64 << 27) | (1u64 << 12)
    let old = SigSet { words: [0; 16] }
    let _ = L.sigprocmask(0, set, mut old)
    let fdset = SigSet { words: [0; 16] }
    fdset.words[0] = (1u64 << 1) | (1u64 << 27)
    let sfd = L.signalfd(-1, fdset, 2048 | 524288)?
    let _ = L.kill(L.getpid(), 28)?
    let _ = L.kill(L.getpid(), 2)?
    let fds: [PollFd; 1] = [PollFd { fd: sfd, events: 1, revents: 0 }]
    let n = L.poll(mut fds, 1000)?
    let info: [u8; 512] = [0; 512]
    let got = L.read(sfd, mut info)?
    let cnt = got.to_u64() / 128
    say("signalfd poll=$n read=$got -> $cnt signals: first signo=${info[0]} second signo=${if cnt > 1 { info[128] } else { 0 }}")
    let r = try L.read(sfd, mut info)
    match r { .Ok(n2) => say("more? $n2"), .Err(e) => say("signalfd drained errno=${e.code}") }
    // restore mask (unblock all)
    let empty = SigSet { words: [0; 16] }
    let _ = L.sigprocmask(2, empty, mut old)
    say("old mask word0 was ${old.words[0]}")
    let _ = L.close(sfd)
}
```

Output: `signalfd poll=1 read=256 -> 2 signals: first signo=2 second signo=28`, `signalfd drained errno=11`,
`old mask word0 was 134221826` (= the three blocked signals). Unblocking in a forked child before exec
(`sigprocmask(SIG_SETMASK, empty)`) is in the p2 `spawn` above.

**(b) A handler written in Blood** (`@c_fn(..., signal_safe: true)`), self-pipe at a fixed fd because there are no
globals; block/unblock shown:

```blood
// in the extern service:
//     fn sigaction(sig: i32, act: SigAction, mut old: SigAction) -> i32 fails { std.os.Errno } = "sigaction";
//     @c_symbol("p4_on_signal")
//     fn on_signal() -> std.ffi.CFn<fn(i32)>;
// @repr(C) @derive(Copy) pub struct SigAction { handler: u64, mask: [u64; 16], flags: i32, pad: i32, restorer: u64 }
// package.blood symbols must include "p4_*" (or "*").
/// Pure-Blood handler: writes the signal number to fd 63 (the self-pipe's write end, dup2'ed there).
@c_fn("p4_on_signal", signal_safe: true)
pub fn p4_on_signal(sig: i32) needs { L } {
    let b: [u8; 1] = [sig.to_u8()]
    let _ = L.write(63, b) ?? 0
}

pub fn say(s: str) needs { L } {
    let _ = L.write(2, s) ?? 0
    let _ = L.write(2, "\n") ?? 0
}

fn t_blood_handler() needs { L } fails { std.os.Errno } {
    let p = Pipe { r: -1, w: -1 }
    let _ = L.pipe2(mut p, 524288 | 2048)?
    let _ = L.dup2(p.w, 63)?
    let _ = L.fcntl(63, 2, 1)?
    let act = SigAction { handler: std.ffi.CFn.raw(L.on_signal()), mask: [0; 16], flags: 0, pad: 0, restorer: 0 }
    let old = SigAction { handler: 0, mask: [0; 16], flags: 0, pad: 0, restorer: 0 }
    let _ = L.sigaction(2, act, mut old)?
    let _ = L.sigaction(28, act, mut old)?
    // block SIGINT, raise it: nothing arrives until unblocked
    let set = SigSet { words: [0; 16] }
    set.words[0] = 1u64 << 1
    let oldm = SigSet { words: [0; 16] }
    let _ = L.sigprocmask(0, set, mut oldm)
    let _ = L.kill(L.getpid(), 2)?
    let fds: [PollFd; 1] = [PollFd { fd: p.r, events: 1, revents: 0 }]
    say("blocked: poll=${L.poll(mut fds, 50)?} (0 = handler not run yet)")
    let _ = L.sigprocmask(1, set, mut oldm)
    let _ = L.kill(L.getpid(), 28)?
    let n = L.poll(mut fds, 1000)?
    let b: [u8; 8] = [0; 8]
    let got = L.read(p.r, mut b)?
    say("unblocked: poll=$n read=$got sigs=${b[0]},${b[1]}")
    // EINTR: child sends SIGWINCH while we block in poll on nothing
    let pid = L.fork()?
    if pid == 0 {
        let none: [PollFd; 1] = [PollFd { fd: -1, events: 0, revents: 0 }]
        let _ = L.poll(mut none, 100) ?? 0
        let _ = L.kill(L.getpid() - 0, 0) ?? 0
        L.exit_now(0)
    }
    let st: i32 = 0
    let _ = L.wait4(pid, mut st, 0, 0)?
    say("child that ran Blood code after fork exited status=$st")
}
```

Output: `blocked: poll=0 (0 = handler not run yet)`, `unblocked: poll=1 read=2 sigs=2,28`.
Notes: `flags: 0` means no `SA_RESTART` (glibc adds SA_RESTORER itself); the handler's `write` may clobber
`errno` (not saved here).

**(c) A handler in C** (flag + self-pipe, saves errno) through `c_sources`:

`package.blood`:

```blood
Package {
    name: "p4"
    version: "0.1.0"
    entry: "p4.main"
    ffi: Ffi {
        symbols: ["p4_*", "awl_*", "getpid", "pipe2", "fork", "dup2", "close", "execve", "wait4", "kill", "poll", "read", "write", "_exit", "fcntl", "sigprocmask", "sigaction", "mmap", "munmap"]
        linux: Link { c_sources: ["shim.c"], c_flags: ["-O2", "-Wall"] }
    }
}
```

`shim.c`:

```c
#include <signal.h>
#include <unistd.h>
#include <errno.h>
static volatile sig_atomic_t awl_flags[65];
static int awl_wake_fd = -1;
static void awl_handler(int sig) {
    int e = errno;
    awl_flags[sig] = 1;
    if (awl_wake_fd >= 0) { char c = (char)sig; (void)!write(awl_wake_fd, &c, 1); }
    errno = e;
}
/* Install the flag-setting handler for sig (no SA_RESTART: blocking calls return EINTR). */
int awl_sig_catch(int sig, int wake_fd) {
    struct sigaction sa = {0};
    sa.sa_handler = awl_handler;
    sigemptyset(&sa.sa_mask);
    awl_wake_fd = wake_fd;
    return sigaction(sig, &sa, 0);
}
/* Read and clear the flag. */
int awl_sig_take(int sig) { int v = awl_flags[sig]; awl_flags[sig] = 0; return v; }
```

```blood
// in the extern service:
//     fn sig_catch(sig: i32, wake_fd: i32) -> i32 = "awl_sig_catch";
//     fn sig_take(sig: i32) -> i32 = "awl_sig_take";
fn t_c_handler() needs { L } fails { std.os.Errno } {
    let p = Pipe { r: -1, w: -1 }
    let _ = L.pipe2(mut p, 524288 | 2048)?
    say("sig_catch(SIGTERM)=${L.sig_catch(15, p.w)}")
    let _ = L.kill(L.getpid(), 15)?
    let b: [u8; 8] = [0; 8]
    let got = L.read(p.r, mut b)?
    say("C handler: pipe read=$got byte=${b[0]} flag=${L.sig_take(15)} flag_again=${L.sig_take(15)}")
    // EINTR visible to a blocking poll
    let pid = L.fork()?
    if pid == 0 {
        let none: [PollFd; 1] = [PollFd { fd: -1, events: 0, revents: 0 }]
        let _ = L.poll(mut none, 100) ?? 0
        let _ = L.kill(L.getpid() + 0, 0) ?? 0
        L.exit_now(0)
    }
    let fds: [PollFd; 1] = [PollFd { fd: -1, events: 0, revents: 0 }]
    let r = try L.poll(mut fds, 5000)
    match r { .Ok(n) => say("poll returned $n"), .Err(e) => say("poll interrupted errno=${e.code} (4=EINTR, by SIGCHLD? no handler -> not)") }
    let st: i32 = 0
    let _ = L.wait4(pid, mut st, 0, 0)?
}
```

Output: `sig_catch(SIGTERM)=0`, `C handler: pipe read=1 byte=15 flag=1 flag_again=0`. (The trailing
`poll(5000)` in that test returned 0 after 5 s: SIGCHLD has no handler, so no EINTR - expected.)
C sources compile and link for the musl static target too (p6).

std alternative: `std.sys.Signals.open([.Int, .Term]) -> SignalWatcher` (linear), `wait(w, .Some(ns))`,
`try_recv(w)`, `poll_fd(w) -> Option<BorrowedFd>` (a signalfd; register with `std.sys.Poll.register_fd`),
`w.close()?`. Verified (`Signals.wait -> 2`, `try_recv -> 15`). `std.sys.Signal` has only
`Int, Term, Hup, Quit, Usr1, Usr2`: **no SIGWINCH, no SIGCHLD, no SIGPIPE** - not enough for awl's TUI.
`std.sys.Process.ignore_sigpipe()` exists (not run).

## 8. Must-haves 4, 5, 9: non-blocking read, files, cloexec and fd passing

Non-blocking + cloexec flags:

```blood
fn t_nonblock() needs { L } fails { std.os.Errno } {
    let p = Pipe { r: -1, w: -1 }
    let _ = L.pipe2(mut p, O_CLOEXEC)?
    let fl = L.fcntl(p.r, 3, 0)?
    let _ = L.fcntl(p.r, 4, fl | O_NONBLOCK)?
    let b: [u8; 16] = [0; 16]
    let r = try L.read(p.r, mut b)
    match r { .Ok(n) => say("nonblock read n=$n"), .Err(e) => say("nonblock read empty pipe errno=${e.code} (11=EAGAIN)") }
    let _ = L.write(p.w, "xyz")?
    say("nonblock read after write n=${L.read(p.r, mut b)?}")
    // cloexec flag get/set
    let fd0 = L.fcntl(p.w, 1, 0)?
    let _ = L.fcntl(p.w, 2, 0)?
    say("FD_CLOEXEC before=$fd0 after=${L.fcntl(p.w, 1, 0)?}")
    let d = L.fcntl(p.w, 1030, 10)?
    say("F_DUPFD_CLOEXEC(>=10) -> $d flags=${L.fcntl(d, 1, 0)?}")
    let _ = L.close(d)
    let _ = L.close(p.r)
    let _ = L.close(p.w)
}
```

Output: `nonblock read empty pipe errno=11 (11=EAGAIN)`, `nonblock read after write n=3`,
`FD_CLOEXEC before=1 after=0`, `F_DUPFD_CLOEXEC(>=10) -> 10 flags=1`.

Passing an extra fd to a child: create everything `O_CLOEXEC`, `dup2(fd, N)` in the child (dup2 clears CLOEXEC
on the copy):

```blood
fn t_fd_pass() needs { L } fails { std.os.Errno } {
    // extra fd 5 for the child: a pipe whose read end is dup2'ed to 5 (dup2 clears CLOEXEC)
    let p = Pipe { r: -1, w: -1 }
    let _ = L.pipe2(mut p, 524288)?
    let o = Pipe { r: -1, w: -1 }
    let _ = L.pipe2(mut o, 524288)?
    let argv: [u64; 4] = [c"sh".as_ptr(), c"-c".as_ptr(), c"cat <&5; ls /proc/self/fd | tr '\\n' ' '".as_ptr(), 0]
    let envp: [u64; 1] = [0]
    let pid = L.fork()?
    if pid == 0 {
        let _ = L.dup2(p.r, 5) ?? 0
        let _ = L.dup2(o.w, 1) ?? 0
        let _ = L.execve(c"/bin/sh", argv, envp) ?? 0
        L.exit_now(127)
    }
    let _ = L.close(p.r)
    let _ = L.close(o.w)
    let _ = L.write(p.w, "via fd 5\n")?
    let _ = L.close(p.w)
    let b: [u8; 256] = [0; 256]
    let total: u64 = 0
    loop {
        let n = L.read(o.r, mut b[total..])?
        if n == 0 { break }
        total += n.to_u64()
    }
    let st: i32 = 0
    let _ = L.wait4(pid, mut st, 0, 0)?
    say("child saw: ${std.text.from_utf8_lossy(b[0..total]).replace("\n", " | ")} status=$st")
}
```

Output: `child saw: via fd 5 | 0 1 2 3 5  status=0` (3 is `ls`'s own directory fd; the CLOEXEC pipe ends did
not leak). awl's `aboveStdio` = `L.fcntl(fd, 1030, 3)`.

Files (open/atomic write by rename/symlink/readlink/access/statx/pread/lseek/flock/getdents64/getcwd), with the
helper wrappers `open` and `statx_path`:

```blood
pub const AT_FDCWD: i32 = -100
pub const O_RDONLY: i32 = 0
pub const O_WRONLY: i32 = 1
pub const O_RDWR: i32 = 2
pub const O_CREAT: i32 = 64
pub const O_EXCL: i32 = 128
pub const O_TRUNC: i32 = 512
pub const O_APPEND: i32 = 1024
pub const O_NONBLOCK: i32 = 2048
pub const O_DIRECTORY: i32 = 65536
pub const O_CLOEXEC: i32 = 524288

pub fn open(path: str, flags: i32, mode: u32) -> i32 needs { L } fails { std.os.Errno } {
    provide { std.mem.Arena } {
        let c = std.ffi.CStr.from_str(path) catch { std.Malformed { .. } => fail std.os.Errno { code: 22 } }
        L.openat(AT_FDCWD, c, flags, mode)?
    }
}

pub fn now_ns(clk: i32) -> u64 needs { L } {
    let ts = Timespec { sec: 0, nsec: 0 }
    let _ = L.clock_gettime(clk, mut ts)
    ts.sec.to_u64() * 1000000000 + ts.nsec.to_u64()
}

pub fn statx_path(path: str, nofollow: bool) -> Statx needs { L } fails { std.os.Errno } {
    provide { std.mem.Arena } {
        let c = std.ffi.CStr.from_str(path) catch { std.Malformed { .. } => fail std.os.Errno { code: 22 } }
        let st = Statx { mask: 0, blksize: 0, attributes: 0, nlink: 0, uid: 0, gid: 0, mode: 0, pad1: 0, ino: 0, size: 0, blocks: 0, attributes_mask: 0, atime_sec: 0, atime_nsec: 0, atime_pad: 0, btime_sec: 0, btime_nsec: 0, btime_pad: 0, ctime_sec: 0, ctime_nsec: 0, ctime_pad: 0, mtime_sec: 0, mtime_nsec: 0, mtime_pad: 0, rdev_major: 0, rdev_minor: 0, dev_major: 0, dev_minor: 0, spare: [0; 14] }
        let _ = L.statx_sys(332, AT_FDCWD.to_i64(), c, if nofollow { 256 } else { 0 }, 2047, mut st)?
        st
    }
}

fn t_fs() needs { L } fails { std.os.Errno } {
    let dir = "/tmp/claude-0/s/888852506525/scratchpad/probes/sys/tmpd3"
    provide { std.mem.Arena } {
        let cdir = std.ffi.CStr.from_str(dir) ?? c"x"
        let _ = L.mkdirat(AT_FDCWD, cdir, 448) ?? 0
    }
    // atomic write: tmp + rename
    let tmp = "$dir/a.tmp"
    let dst = "$dir/a.txt"
    let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 420)?
    let _ = L.write(fd, "hello file\n")?
    let _ = L.fsync(fd)?
    let _ = L.close(fd)
    provide { std.mem.Arena } {
        let a = std.ffi.CStr.from_str(tmp) ?? c"x"
        let b = std.ffi.CStr.from_str(dst) ?? c"x"
        let _ = L.renameat(AT_FDCWD, a, AT_FDCWD, b)?
        let lnk = std.ffi.CStr.from_str("$dir/lnk") ?? c"x"
        let _ = L.unlinkat(AT_FDCWD, lnk, 0) ?? 0
        let _ = L.symlinkat(c"a.txt", AT_FDCWD, lnk)?
        let rb: [u8; 256] = [0; 256]
        let n = L.readlinkat(AT_FDCWD, lnk, mut rb)?
        say("readlink -> ${std.text.from_utf8_lossy(rb[0..n.to_u64()])}")
        let acc = try L.faccessat(AT_FDCWD, c"/usr/bin/env", 1, 0)
        say("access X_OK /usr/bin/env ok=${acc.is_ok()}")
        let acc2 = try L.faccessat(AT_FDCWD, c"/nonexistent-zz", 0, 0)
        match acc2 { .Ok(v) => say("? v=$v"), .Err(e) => say("access nonexistent errno=${e.code}") }
        let nx = std.ffi.CStr.from_str("/nonexistent-zz") ?? c"x"
        let acc3 = try L.faccessat(AT_FDCWD, nx, 0, 0)
        match acc3 { .Ok(v) => say("? v=$v"), .Err(e) => say("access3 nonexistent errno=${e.code}") }
        let acc4 = try L.unlinkat(AT_FDCWD, nx, 0)
        match acc4 { .Ok(v) => say("? v=$v"), .Err(e) => say("unlink nonexistent errno=${e.code}") }
    }
    let st = statx_path(dst, true)?
    say("statx a.txt mode=${st.mode} (fmt=${st.mode & 61440}) size=${st.size} mtime=${st.mtime_sec}.${st.mtime_nsec} ino=${st.ino}")
    let sl = statx_path("$dir/lnk", true)?
    say("statx lnk nofollow fmt=${sl.mode & 61440} islnk=${(sl.mode & 61440) == 40960}")
    // read file back with pread + lseek
    let rfd = open(dst, O_RDONLY | O_CLOEXEC, 0)?
    let buf: [u8; 64] = [0; 64]
    let n = L.pread(rfd, mut buf, 6)?
    say("pread@6 -> '${std.text.from_utf8_lossy(buf[0..n.to_u64()]).trim()}' end=${L.lseek(rfd, 0, 2)?}")
    // flock: exclusive nonblocking, second open fails EWOULDBLOCK
    let _ = L.flock(rfd, 2 | 4)?
    let rfd2 = open(dst, O_RDONLY | O_CLOEXEC, 0)?
    let r2 = try L.flock(rfd2, 2 | 4)
    match r2 { .Ok(_) => say("flock second: got it (unexpected)"), .Err(e) => say("flock second: errno=${e.code} (11=EAGAIN)") }
    let _ = L.flock(rfd, 8)?
    let _ = L.close(rfd2)
    let _ = L.close(rfd)
    // directory listing with getdents64
    let dfd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0)?
    let dbuf = DentBuf { b: [0; 4096] }
    loop {
        let got = L.getdents64_sys(217, dfd.to_i64(), mut dbuf, 4096)?
        if got <= 0 { break }
        let off: u64 = 0
        while off < got.to_u64() {
            let reclen = dbuf.b[off + 16].to_u64() | (dbuf.b[off + 17].to_u64() << 8)
            let dtype = dbuf.b[off + 18]
            let name_start = off + 19
            let e: u64 = name_start
            while dbuf.b[e] != 0 { e += 1 }
            say("  dirent type=$dtype name=${std.text.from_utf8_lossy(dbuf.b[name_start..e])}")
            off += reclen
        }
    }
    let _ = L.close(dfd)
    let cw: [u8; 4096] = [0; 4096]
    let p = L.getcwd(mut cw)
    let e: u64 = 0
    while cw[e] != 0 { e += 1 }
    say("getcwd ptr_nonnull=${p != 0} -> ${std.text.from_utf8_lossy(cw[0..e])}")
}
```

Output (excerpt): `readlink -> a.txt`, `access X_OK /usr/bin/env ok=true`, `access nonexistent errno=2`,
`statx a.txt mode=33188 (fmt=32768) size=11 mtime=1798048478.388873145 ino=786498`,
`statx lnk nofollow fmt=40960 islnk=true`, `pread@6 -> 'file' end=11`, `flock second: errno=11 (11=EAGAIN)`,
`dirent type=8 name=a.txt` / `type=4 name=.` / `type=10 name=lnk` / `type=12 name=s.sock`, `getcwd ... -> /.../p3`.

More file ops (dup, pwrite, ftruncate, fchmod, linkat, renameat2 NOREPLACE, fchmodat, chdir, rlimit, madvise,
setsid in a child, ppoll, waitid):

```blood
fn t_more() needs { L } fails { std.os.Errno } {
    let dir = "/tmp/claude-0/s/888852506525/scratchpad/probes/sys/tmpd3"
    let fd = open("$dir/m.txt", O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 384)?
    let d = L.dup(fd)?
    let _ = L.pwrite(d, "0123456789", 0)?
    let _ = L.ftruncate(fd, 4)?
    let _ = L.fchmod(fd, 420)?
    say("dup=$d size_after_truncate=${L.lseek(fd, 0, 2)?} mode=${statx_path("$dir/m.txt", true)?.mode & 511}")
    let _ = L.close(d)
    let _ = L.close(fd)
    provide { std.mem.Arena } {
        let a = std.ffi.CStr.from_str("$dir/m.txt") ?? c"x"
        let b = std.ffi.CStr.from_str("$dir/m2.txt") ?? c"x"
        let _ = L.unlinkat(AT_FDCWD, b, 0) ?? 0
        let _ = L.linkat(AT_FDCWD, a, AT_FDCWD, b, 0)?
        let r = try L.renameat2_sys(316, AT_FDCWD.to_i64(), a, AT_FDCWD.to_i64(), b, 1)
        match r { .Ok(_) => say("renameat2 NOREPLACE: replaced?!"), .Err(e) => say("renameat2 NOREPLACE onto existing errno=${e.code} (17=EEXIST)") }
        let _ = L.fchmodat(AT_FDCWD, b, 384, 0)?
        let _ = L.chdir(std.ffi.CStr.from_str(dir) ?? c"/")?
    }
    let rl = Rlimit { cur: 0, max: 0 }
    let _ = L.getrlimit(7, mut rl)?
    let _ = L.setrlimit(7, rl)?
    let addr = L.mmap(0, 1048576, 3, 2 | 32, -1, 0)
    say("madvise=${L.madvise(addr, 1048576, 4)}")
    let pid = L.fork()?
    if pid == 0 {
        let sid = L.setsid()
        L.exit_now(if sid > 0 { 42 } else { 1 })
    }
    let fds: [PollFd; 1] = [PollFd { fd: -1, events: 0, revents: 0 }]
    let pp = L.ppoll(mut fds, Timespec { sec: 0, nsec: 100000000 }, 0)?
    let si = SigInfo { signo: 0, errno_: 0, code: 0, pad0: 0, pid: 0, uid: 0, status: 0, pad: [0; 25] }
    let _ = L.waitid(1, pid.to_u32(), mut si, 4 | 1 | 16777216)?
    say("ppoll(100ms)=$pp waitid NOHANG|NOWAIT: pid_match=${si.pid == pid} code=${si.code} status=${si.status}")
    let st: i32 = 0
    let _ = L.wait4(pid, mut st, 0, 0)?
    say("setsid child exit=${(st >> 8) & 255}")
}
```

Output: `dup=4 size_after_truncate=4 mode=420`, `renameat2 NOREPLACE onto existing errno=17 (17=EEXIST)`,
`madvise=0`, `ppoll(100ms)=0 waitid NOHANG|NOWAIT: pid_match=true code=1 status=42`, `setsid child exit=42`.

std alternative for files (no FFI, verified in p5): `std.sys.Fs.write_atomic(path, bytes)`,
`std.sys.write_text`, `Fs.rename`, `Fs.remove`, `Fs.make_dir_all`, `Fs.exists(p)?`, `Fs.read_text`,
`Fs.stat(p)` / `Fs.lstat(p)` -> `Stat { kind: File|Dir|Symlink|Other, len, modified: Timestamp { ns }, inode, mode: u16, dev }`
(`st.len` is a field), `Fs.list(dir) -> Vec<DirEntry { name, kind }>`, `Fs.resolve(".")` (cwd),
`Fs.with_lock(path, std.os.FlockMode.ExclusiveNonBlocking) { () -> u64 => 42 }?`, `Fs.open(path, OpenHow.X) -> std.os.Fd`
(linear), `Fs.lock(fd, mode)`. Output: `stat a.txt kind=file len=7 mode=33188 mtime_ns=1798048262932860337 inode=819224`,
`lstat lnk kind=symlink`. These take `str` paths (awl paths are bytes; non-UTF-8 names need the `_os` variants).

## 9. Must-haves 6, 7, 8: env, argv, exit code, cwd, isatty, clocks, sleep, random, tty

std, no FFI (p5), `provide { std.sys.Host }`:

```blood
fn t_env() needs { std.sys.Stdio, std.sys.Env, std.sys.Fs } fails { std.sys.IoError } {
    let args = std.os.args()
    say("argc(after program)=${args.len()} first=${args.get_cloned(0) ?? "<none>"} arg(1)=${std.sys.Env.arg(1) ?? "<none>"}")
    say("HOME=${std.sys.Env.var("HOME") ?? "<unset>"} NOPE=${std.sys.Env.var("NOPE_X") ?? "<unset>"} nvars=${std.sys.Env.vars_bytes().len()}")
    say("is_tty(0)=${std.sys.Stdio.is_tty(0)} is_tty(1)=${std.sys.Stdio.is_tty(1)} is_tty(2)=${std.sys.Stdio.is_tty(2)}")
    say("resolve('.')=${std.sys.Fs.resolve(".")?}")
}

fn t_clock() needs { std.sys.Stdio, std.sys.Clock, std.sys.Random } {
    let t0 = std.sys.Clock.now()
    std.sys.Clock.sleep(std.time.Duration { ns: 30000000 })
    let t1 = std.sys.Clock.now()
    say("mono delta=${(t1 - t0) / 1000}us wall_ns=${std.sys.Clock.wall().ns}")
    let r = std.sys.Random.bytes(8) catch { std.os.Errno { .. } => [] }
    say("random n=${r.len()} b0=${r.get_cloned(0) ?? 0}")
}
```

Run as `echo | ./p5bin one two`: `argc(after program)=2 first=one arg(1)=two` (`std.os.args()[0]` is the first
argument, not the program), `HOME=/root NOPE=<unset> nvars=204`, `is_tty(0)=false ...` (under `script`:
`is_tty(0)=true`), `resolve('.')=/.../p5`, `mono delta=30137us wall_ns=1798048262937067972`, `random n=8`,
exit status 7 from `main() -> u8`. Program name: `std.sys.Env.arg0_bytes() -> Option<Bytes>` gave `./p7bin`.
`std.sys.cwd()` needs the extern `std.sys.FsSys` (not tried); `L.getcwd` and `Fs.resolve(".")` both work.

libc versions (p3): `clock_gettime(1 | 0)`, `nanosleep`, `getrandom`:
`mono slept=20122us wall_s=1798048087`, `getrandom n=16`.

TTY (p3, run under `script` with `stty rows 33 cols 101`):

```blood
fn t_tty() needs { L } {
    let ws = Winsize { row: 0, col: 0, xpixel: 0, ypixel: 0 }
    let r = try L.ioctl_winsize(1, 21523, mut ws)
    match r { .Ok(_) => say("winsize ${ws.row}x${ws.col}"), .Err(e) => say("TIOCGWINSZ stdout errno=${e.code} (25=ENOTTY) -> not a tty") }
    let t = Termios { iflag: 0, oflag: 0, cflag: 0, lflag: 0, line: 0, cc: [0; 32], ispeed: 0, ospeed: 0 }
    let r2 = try L.ioctl_termios(0, 21505, mut t)
    match r2 { .Ok(_) => say("TCGETS lflag=${t.lflag} VMIN=${t.cc[6]} VTIME=${t.cc[5]}"), .Err(e) => say("TCGETS stdin errno=${e.code}") }
    if r2.is_ok() {
        let raw = t
        raw.lflag = raw.lflag & ~(2u32 | 8u32 | 1u32 | 32768u32)
        raw.iflag = raw.iflag & ~(1024u32 | 256u32 | 2u32)
        raw.cc[6] = 1
        raw.cc[5] = 0
        let s1 = try L.ioctl_termios(0, 21506, mut raw)
        let chk = Termios { iflag: 0, oflag: 0, cflag: 0, lflag: 0, line: 0, cc: [0; 32], ispeed: 0, ospeed: 0 }
        let _ = L.ioctl_termios(0, 21505, mut chk) ?? 0
        say("TCSETS raw ok=${s1.is_ok()} lflag_now=${chk.lflag} icanon_off=${(chk.lflag & 2) == 0}\r")
        let s2 = try L.ioctl_termios(0, 21506, mut t)
        say("restored ok=${s2.is_ok()}")
    }
}
```

Output: `winsize 33x101`, `TCGETS lflag=35387 VMIN=1 VTIME=0`, `TCSETS raw ok=true lflag_now=2608 icanon_off=true`,
`restored ok=true`; without a tty: `TIOCGWINSZ stdout errno=25` (awl's `isatty`). `Termios` layout: 4 x u32 flags,
`line: u8`, `cc: [u8; 32]` (VTIME=5, VMIN=6), `ispeed`, `ospeed` = 60 bytes.
std has `std.sys.Tty.winsize(fd: std.os.Fd)`, `raw_mode(fd) -> TtyMode`, `restore(fd, mode)` and
`std.os.term_winsize(fd: i32)` (needs `std.os.Libc`): **UNVERIFIED**, not run.

## 10. Sockets, misc kernel interfaces, shared memory, seccomp, C-side state

```blood
fn t_sock() needs { L } fails { std.os.Errno } {
    // TCP listener on 127.0.0.1:0, connect to it, poll, accept, send, recv
    let ls = L.socket(2, 1 | 524288, 0)?
    let addr = SockAddrIn { family: 2, port_be: 0, addr: [127, 0, 0, 1], zero: [0; 8] }
    let _ = L.bind_in(ls, addr, 16)?
    let _ = L.listen(ls, 8)?
    let alen: u32 = 16
    let _ = L.getsockname_in(ls, mut addr, mut alen)?
    let port = ((addr.port_be & 255) << 8) | (addr.port_be >> 8)
    let c = L.socket(2, 1 | 524288, 0)?
    let one: i32 = 1
    let _ = L.setsockopt_int(c, 6, 1, mut one, 4)?
    let _ = L.connect_in(c, addr, 16)?
    let fds: [PollFd; 1] = [PollFd { fd: ls, events: 1, revents: 0 }]
    let n = L.poll(mut fds, 1000)?
    let a = L.accept4(ls, 0, 0, 524288)?
    let _ = L.sendto(c, "ping", 16384, 0, 0)?
    let b: [u8; 16] = [0; 16]
    let got = L.recvfrom(a, mut b, 0, 0, 0)?
    let soerr: i32 = -1
    let sl: u32 = 4
    let _ = L.getsockopt_int(c, 1, 4, mut soerr, mut sl)?
    say("tcp port=$port poll=$n recv=$got '${std.text.from_utf8_lossy(b[0..got.to_u64()])}' SO_ERROR=$soerr")
    let _ = L.shutdown(c, 2)?
    let _ = L.close(a)
    let _ = L.close(c)
    let _ = L.close(ls)
    // unix socketpair SEQPACKET
    let sp = Pipe { r: -1, w: -1 }
    let _ = L.socketpair(1, 5 | 524288, 0, mut sp)?
    let _ = L.write(sp.r, "one")?
    let _ = L.write(sp.r, "three")?
    let g1 = L.read(sp.w, mut b)?
    let g2 = L.read(sp.w, mut b)?
    say("seqpacket packets $g1 $g2")
    let _ = L.close(sp.r)
    let _ = L.close(sp.w)
    // unix stream socket bind/connect by path
    let us = L.socket(1, 1 | 524288, 0)?
    let ua = SockAddrUn { family: 1, path: [0; 108] }
    let p = "/tmp/claude-0/s/888852506525/scratchpad/probes/sys/tmpd3/s.sock"
    let pb: [u8] = p
    for i in 0..pb.len() { ua.path[i] = pb[i] }
    provide { std.mem.Arena } {
        let _ = L.unlinkat(AT_FDCWD, std.ffi.CStr.from_str(p) ?? c"x", 0) ?? 0
    }
    let _ = L.bind_un(us, ua, 110)?
    let _ = L.listen(us, 1)?
    let uc = L.socket(1, 1 | 524288, 0)?
    let _ = L.connect_un(uc, ua, 110)?
    say("unix connect ok")
    let _ = L.close(uc)
    let _ = L.close(us)
}
```

Output: `tcp port=49093 poll=1 recv=4 'ping' SO_ERROR=0`, `seqpacket packets 3 5`, `unix connect ok`.
(`port_be` is network order: build with `((p & 255) << 8) | (p >> 8)`. Non-blocking connect + `SO_ERROR` is the
same calls; DNS is awl's own code over UDP `sendto`/`recvfrom`.)

```blood
fn t_misc() needs { L } fails { std.os.Errno } {
    let u = Utsname { sysname: [0; 65], nodename: [0; 65], release: [0; 65], version: [0; 65], machine: [0; 65], domain: [0; 65] }
    let _ = L.uname(mut u)
    say("uname machine=${std.text.from_utf8_lossy(u.machine[0..6])}")
    let rl = Rlimit { cur: 0, max: 0 }
    let _ = L.getrlimit(7, mut rl)?
    say("RLIMIT_NOFILE cur=${rl.cur}")
    let m = L.memfd_create(c"awl-probe", 1)?
    let _ = L.write(m, "memfd data")?
    let b: [u8; 16] = [0; 16]
    say("memfd fd=$m pread=${L.pread(m, mut b, 0)?}")
    let _ = L.close(m)
    let ino = L.inotify_init1(524288 | 2048)?
    let wd = L.inotify_add_watch(ino, c"/tmp/claude-0/s/888852506525/scratchpad/probes/sys/tmpd3", 256 | 512)?
    let f = open("/tmp/claude-0/s/888852506525/scratchpad/probes/sys/tmpd3/new.txt", O_WRONLY | O_CREAT | O_CLOEXEC, 420)?
    let _ = L.close(f)
    let ib: [u8; 512] = [0; 512]
    let got = L.read(ino, mut ib)?
    say("inotify wd=$wd read=$got mask=${ib[4].to_u32() | (ib[5].to_u32() << 8)} name=${std.text.from_utf8_lossy(ib[16..23])}")
    let _ = L.close(ino)
    let pfd = L.syscall2(434, L.getpid().to_i64(), 0)?
    let alive = try L.syscall4(424, pfd, 0, 0, 0)
    say("pidfd_open=$pfd pidfd_send_signal(0) ok=${alive.is_ok()}")
    let _ = L.close(pfd.to_i32())
    let _ = L.prctl(4, 0, 0, 0, 0)?
    let addr = L.mmap(0, 1048576, 3, 2 | 32 | 16384, -1, 0)
    say("mmap anon ok=${addr != 18446744073709551615} munmap=${L.munmap(addr, 1048576)}")
    let bad = try L.close_range_sys(436, 1000, 2000, 0)
    say("close_range ok=${bad.is_ok()}")
}
```

Output: `uname machine=x86_64`, `RLIMIT_NOFILE cur=20000`, `memfd fd=3 pread=10`,
`inotify wd=1 read=32 mask=256 name=new.txt`, `pidfd_open=3 pidfd_send_signal(0) ok=true`,
`mmap anon ok=true munmap=0`, `close_range ok=true`.

Raw memory (awl: MAP_SHARED state between forked processes, NORESERVE buffers):

```blood
fn t_unsafe() needs { L, std.Unsafe } {
    let addr = L.mmap(0, 4096, 3, 1 | 32, -1, 0)
    let p = std.ffi.MutPtr.from_raw<u64>(addr)
    p.write_at(3, 0xdeadbeef)
    say("MAP_SHARED mem word3=${p.read_at(3)} via std.Unsafe")
}

pub fn main() -> u8 {
  provide { L } {
    try {
        t_blood_handler()?
        t_c_handler()?
        t_fd_pass()?
        provide { std.Unsafe } { t_unsafe() }
        0
    } catch { std.os.Errno { code } => { say("FAILED errno=$code"); 1 } }
  }
}
```

Output: `MAP_SHARED mem word3=3735928559 via std.Unsafe`. (A `mmap`ed region cannot be turned into a Blood
`[u8]` slice by any function I found: **blocker-ish**, see below; access is word-by-word through `MutPtr`.)

seccomp + C-held global + bundle + test (p6, also built musl-static):

`package.blood`:

```blood
Package {
    name: "p6"
    version: "0.1.0"
    entry: "p6.main"
    ffi: Ffi {
        symbols: ["*"]
        linux: Link { c_sources: ["shim.c"], c_flags: ["-O2", "-Wall"] }
    }
}
```

`shim.c`:

```c
#include <stddef.h>
#include <stdint.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>
/* filter: n sock_filter records (8 bytes each: u16 code, u8 jt, u8 jf, u32 k) */
int awl_seccomp(const struct sock_filter *f, size_t n) {
    struct sock_fprog prog = { .len = (unsigned short)n, .filter = (struct sock_filter *)f };
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) return -1;
    return (int)syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, 0, &prog);
}
static long awl_cell;
long awl_cell_get(void) { return awl_cell; }
void awl_cell_set(long v) { awl_cell = v; }
```

`main.blood`:

```blood
namespace p6

@repr(C) @derive(Copy)
pub struct SockFilter { code: u16, jt: u8, jf: u8, k: u32 }

pub extern service L {
    fn getpid() -> i32 = "getpid";
    fn write(fd: i32, buf: [u8]) -> i64 fails { std.os.Errno } = "write";
    fn fork() -> i32 fails { std.os.Errno } = "fork";
    fn wait4(pid: i32, mut status: i32, options: i32, rusage: u64) -> i32 fails { std.os.Errno } = "wait4";
    fn exit_now(code: i32) = "_exit";
    fn seccomp(f: [SockFilter]) -> i32 fails { std.os.Errno } = "awl_seccomp";
    fn socket(domain: i32, ty: i32, proto: i32) -> i32 fails { std.os.Errno } = "socket";
    fn cell_get() -> i64 = "awl_cell_get";
    fn cell_set(v: i64) = "awl_cell_set";
}

pub bundle Os = { L }

/// no `needs`: a helper that wires the extern service itself
pub fn pid_quiet() -> i32 needs { Os } { L.getpid() }

pub fn say(s: str) needs { Os } {
    let _ = L.write(2, s) ?? 0
    let _ = L.write(2, "\n") ?? 0
}

pub fn via_bundle() -> i32 needs { Os } { L.getpid() }

pub fn bump() -> i64 needs { Os } {
    L.cell_set(L.cell_get() + 1)
    L.cell_get()
}

fn t_seccomp() needs { L } fails { std.os.Errno } {
    // allow everything except socket(2) (x86-64 nr 41) -> EPERM
    let f: [SockFilter; 4] = [
        SockFilter { code: 32, jt: 0, jf: 0, k: 0 },
        SockFilter { code: 21, jt: 0, jf: 1, k: 41 },
        SockFilter { code: 6, jt: 0, jf: 0, k: 327681 },
        SockFilter { code: 6, jt: 0, jf: 0, k: 2147418112 },
    ]
    let pid = L.fork()?
    if pid == 0 {
        let r = L.seccomp(f) ?? -1
        let s = try L.socket(2, 1, 0)
        let code = match s { .Ok(_) => 50, .Err(e) => e.code }
        L.exit_now(if r == 0 { code } else { 99 })
    }
    let st: i32 = 0
    let _ = L.wait4(pid, mut st, 0, 0)?
    say("seccomp child exit=${(st >> 8) & 255} (1 = socket() got EPERM under the filter)")
}

pub fn main() -> u8 {
    provide { Os } {
        say("helper: pid=${pid_quiet()}")
        say("C-held global cell: ${bump()} ${bump()} ${bump()}")
        say("via bundle: ${via_bundle()}")
        t_seccomp() catch { std.os.Errno { code } => say("errno $code") }
    }
    0
}

test "extern service in a test" {
    provide { L } { assert L.getpid() > 0 }
    provide { Os } {
        assert pid_quiet() > 0
        assert bump() >= 1
    }
}
```

Output: `helper: pid=23312`, `C-held global cell: 1 2 3`, `via bundle: 23312`,
`seccomp child exit=1 (1 = socket() got EPERM under the filter)`; `blood test`: `passed=1`.
(awl mostly writes the BPF program into a memfd for `bwrap --seccomp FD`: that needs only `write`.)

## 11. Things to know when porting

- `L.close(fd)` etc. return values must be bound or discarded: `let _ = L.close(fd)`.
- An op declared with `fails` must be handled at each call: `?`, `?? v`, `try`, or `catch`.
- After `fork()`: `if pid == 0 { ...; L.exit_now(127) }` - the compiler accepts code after the `if` without an
  `else` although `exit_now` returns `()` in the type system; nothing after it runs in the child.
- Fixed buffers: `let buf: [u8; 4096] = [0; 4096]`; pass `mut buf`; slice results `buf[0..n.to_u64()]`;
  text from bytes: `std.text.from_utf8_lossy(bytes)`.
- Blood integer conversions are explicit: `fd.to_i64()`, `n.to_u64()`, `pid.to_u32()`; negative pid for a group:
  `L.kill(0 - pid, 9)`.
- SIGPIPE is at its default when `main` starts (the runtime does not touch it): block it as awl does, or the
  process dies on a closed pipe.
- The runtime's SIGSEGV/SIGBUS/SIGILL/SIGFPE/SIGTRAP/SIGABRT handlers are reset by `execve`; a forked child
  that does not exec keeps them (harmless).
- Build cost: `blood build` of p3 (about 330 lines + the binding) after a one-line edit: 0.69 s.
- Exit paths: `main` returning `u8`; `L.exit_now(code)` for immediate exit (no `defer`s run);
  `std.sys.Process.exit(code)` exists (not run). An uncaught failure prints `blood failure:` and exits 1,
  a trap exits 101 or 1 (both from the Blood docs, not run).
