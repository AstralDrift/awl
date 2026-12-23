# Blood for awl: terminal I/O (A) and build & tooling (B)

Toolchain probed: `blood 0.0.19 (#5e13f0cd, store vintage #c0ae8ad1)`, Linux x86_64, clang 18.1.3, ld.lld 18.
All probe projects are under `/tmp/claude-0/s/888852506525/scratchpad/probes/tty-build/`
(`ttyp`, `ttyp2`, `trapp`, `uni`, `rd`, `hello`, `hfetch`, `syn`, `syn2`, `ns`; drivers `drive.py`, `st.py`, `par.sh`, `spawn.c`, `rss.py`).
Everything below was compiled and run unless marked **UNVERIFIED**.

## 0. Verdicts (read this first)

| Question | Answer |
|---|---|
| Raw mode exactly as awl sets it (ISIG toggled, OPOST kept, VQUIT off) | Yes: `std.os.Libc.ioctl(fd, 0x5401/0x5402/0x5403, mut std.os.SockValue)`. `std.sys.Tty.raw_mode` is `cfmakeraw` (clears OPOST and ISIG): **not** what awl does, do not use it. |
| Window size | `std.os.Libc.ioctl(1, std.os.TIOCGWINSZ, mut v)`; rows = low 16 bits of the u32 at 0, cols = high 16 bits. (`std.sys.Tty.winsize(fd)` does the same.) |
| poll on stdin + other fds with a timeout | `std.os.Libc.poll(mut std.os.PollBatch, std.ffi.CNfds.from_u64(n), timeout_ms)`; a batch holds 16 `PollFd`. Same syscall awl makes. |
| SIGWINCH / SIGINT / SIGTERM / SIGCONT as fds | `std.sys.Signals` watches only Int, Term, Hup, Quit, Usr1, Usr2 (no WINCH, no CONT). Declare your own `extern service` for `signalfd` + `sigprocmask` (8 lines); works on glibc, musl, x86_64, aarch64. |
| One write per frame | Build the frame in `std.bytes.Bytes`, write with one `std.os.Libc.write(1, bytes)` (loop on short writes). strace shows exactly one `write(2)` per frame. `std.sys.Stdio.write_out` is also an unbuffered write loop. |
| Restore on exit / signal | Normal exit and signals: your own code (signals arrive on the signalfd, as in awl). |
| Restore on trap (bounds, overflow, assert) | `defer` does **not** run on a trap. `std.os.ExitCleanup.register(out_fd, inverse_bytes, input_fd, 0)` restores termios and writes the inverse bytes when the process traps. Verified. |
| Width / graphemes in std | `std.text.char_width`, `grapheme_width`, `str_width`, `next_grapheme`, `grapheme_count` exist and are UAX #29/#11 cluster-based. They do **not** match awl's per-code-point `screen.cells` (ZWJ family: std 2, awl 6; flag: std 2 per pair as one cluster, awl 1+1; U+FE0F: std 0, awl 1). Port awl's table. |
| pkg/tui, pkg/terminal, pkg/vt for a byte-faithful port | No. Port awl's renderer onto raw fd writes (section A.6). |
| Static binary | Yes: `--target x86_64-unknown-linux-musl` (needs `musl-dev`); static, 114 KB hello. |
| Cross linux-aarch64 from x86_64 | Yes, static musl: `BLOOD_MUSL_SYSROOT=DIR blood build --target aarch64-unknown-linux-musl`; ran under qemu, including the pty probe. |
| Runs on old x86-64 CPUs | Only with `BLOOD_CPU=generic`; the default is x86-64-v3 (AVX2), the program will not start on older CPUs. |
| Several `blood test` in ONE project dir, shared `.blood/store` | **Unsafe**: about 11 % spurious exit-2 refusals under 4 testers + edits (no lasting corruption). `--db DIR` per process: 0 failures in 160 runs. A cold store costs about 0.5 s and 75 MB. |
| One broken file breaks everybody | **Yes**: a parse error or an unbound name in ANY `.blood` file of the package refuses every `check`/`test`/`build` in that tree, also with `--db`. A type error inside a function body only refuses what reaches it. |
| Mutable globals | None: `var`/`static`/`let` at top level are refused (`a top-level value is a const`). awl's file-level `var`s must live in structs passed `mut`. |

## A. Terminal

### A.1 What awl does (from src/tui.zig, src/sys.zig, src/screen.zig, src/ui.zig, tests/tui.py)

- `TCGETS` once into `orig`; `setMode(signals)`: from `orig`, clear `ECHO`, `ICANON`, `IEXTEN`, set `ISIG = signals`, clear `IXON`, `ICRNL`, `VMIN=1`, `VTIME=0`, `VQUIT=0`; `TCSETS`. **OPOST stays on** (a `\n` awl writes becomes `\r\n` in the tty).
  Raw (ISIG off) while typing; ISIG on while the agent runs, so Ctrl-C is SIGINT.
- After each `setMode`: `\x1b[?2004h` (bracketed paste). `restore()`: `TCSETSW orig`, then `\x1b[?2004l\x1b[?1004l\x1b[?25h\x1b[0m`, and `\x1b[23;2t` if the title was saved with `\x1b[22;2t`.
- Focus reports `\x1b[?1004h`. Full-screen mode: `\x1b[?1049h` + mouse `\x1b[?1000h\x1b[?1002h\x1b[?1006h` + `\x1b[H\x1b[2J`; off: mouse `l` codes + `\x1b[?25h\x1b[?1049l`, then the transcript is printed to the normal screen.
- Every frame is one buffer bracketed by `\x1b[?2026h` … `\x1b[?2026l` (synchronized output), cursor hidden `\x1b[?25l` while drawing; inline frames also use `\x1b[?7l` / `\x1b[?7h`, `\x1b[J`, `\x1b7`.
- Signals: SIGINT and SIGPIPE blocked at start; SIGINT read from a `signalfd(SFD_NONBLOCK|SFD_CLOEXEC)`; the TUI widens that fd to INT, TERM, QUIT, HUP (`catchQuit`) and on a non-INT signal runs `restore` and exits `128+N`. SIGWINCH has its own signalfd (`watchResize`), SIGCONT another (selcopy).
- Waiting is `poll()` on stdin + sigfd + winch fd + an event fd, with a ms timeout (http.wait, tui).
- `TIOCGWINSZ` on stdout for rows/cols (defaults 24/80), `TIOCOUTQ` (0x5411) on stdout to skip animation frames while output is still queued.
- Clipboard: OSC 52 `\x1b]52;c;<base64>\x07`. Title: `\x1b]2;…\x07`.
- Width: `screen.cells()` is a per-code-point table (0 for a few joiner ranges, 2 for a hand-picked wide list, else 1); `fit.escape()` measures escape sequences. tests/tui.py re-implements a terminal (`screen(data, rows, cols)`) and asserts on exact bytes such as `\x1b[?2004h`, `\x1b7\x1b[?25l`, `\x1b[?2026l`, `\x1b[?2004l\x1b[0m` at exit.
- tests/tui.py drives the binary with `pty.fork()`, sets the size with `fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))`, and reads the version from `build.zig.zon`.

### A.2 Manifest needed

`std.os.Libc`, any `extern service` and `std.os.ExitCleanup` need an `ffi` block. Only your own C symbols are listed; `std.os.Libc` alone would be `ffi: Ffi {}`.

```blood
Package {
    name: "ttyp"
    version: "0.1.0"
    entry: "ttyp.main"
    ffi: Ffi { symbols: ["signalfd", "sigprocmask"] }
}
```

### A.3 The complete working probe (`probes/tty-build/ttyp2/main.blood`)

Built with `blood build -o ttyp2`, also for `x86_64-unknown-linux-musl` and `aarch64-unknown-linux-musl`, driven through a pty by `drive.py`.

```blood
namespace ttyp2

/// glibc/musl `sigset_t`: 128 bytes.
@derive(Copy)
@repr(C)
pub struct SigSet {
    bits: [u64; 16],
}

pub extern service Sys {
    fn signalfd(fd: i32, mask: SigSet, flags: i32) -> i32 fails { std.os.Errno } = "signalfd";
    fn sigprocmask(how: i32, set: SigSet, mut old: SigSet) -> i32 fails { std.os.Errno } = "sigprocmask";
}

const TCGETS: u64 = 0x5401
const TCSETS: u64 = 0x5402
const TCSETSW: u64 = 0x5403
const SIGINT: u64 = 2
const SIGTERM: u64 = 15
const SIGWINCH: u64 = 28

fn sigset(sigs: [u64]) -> SigSet {
    let s = SigSet { bits: [0; 16] }
    for g in sigs {
        s.bits[0] |= 1 << (g - 1)
    }
    s
}

fn out(b: [u8]) needs { std.os.Libc } {
    let at: u64 = 0
    while at < b.len() {
        let n: i64 = std.os.Libc.write(1, b[at..]) ?? -1
        if n <= 0 { return }
        at += n.to_u64()
    }
}

fn winsize() -> (u64, u64) needs { std.os.Libc } {
    let v = std.os.SockValue { bytes: [0; 128] }
    let rc: i32 = std.os.Libc.ioctl(1, std.os.TIOCGWINSZ, mut v) ?? -1
    if rc < 0 { return (24, 80) }
    let cells: u32 = std.os.SockValue.load_u32_le(v, 0)
    ((cells & 65535).to_u64(), (cells >> 16).to_u64())
}

/// awl's setMode: ECHO, ICANON, IEXTEN off; ISIG as asked; IXON, ICRNL off; VMIN 1, VTIME 0, VQUIT 0.
/// Kernel termios: iflag u32 @0, oflag @4, cflag @8, lflag @12, c_line u8 @16, c_cc[19] @17.
fn raw_of(orig: std.os.SockValue, signals: bool) -> std.os.SockValue {
    let t = orig
    let iflag: u32 = std.os.SockValue.load_u32_le(t, 0)
    let lflag: u32 = std.os.SockValue.load_u32_le(t, 12)
    let l: u32 = lflag & ~(0x8u32 | 0x2u32 | 0x8000u32 | 0x1u32)   // ECHO ICANON IEXTEN ISIG
    let l2: u32 = if signals { l | 0x1 } else { l }
    std.os.SockValue.put_u32_le(mut t, 0, iflag & ~(0x400u32 | 0x100u32))   // IXON ICRNL
    std.os.SockValue.put_u32_le(mut t, 12, l2)
    t.bytes[17 + 6] = 1   // VMIN
    t.bytes[17 + 5] = 0   // VTIME
    t.bytes[17 + 1] = 0   // VQUIT
    t
}

fn hex(mut b: std.bytes.Bytes, x: u8) {
    let d: [u8; 16] = b"0123456789abcdef"
    b.push_byte(d[(x >> 4).to_u64()])
    b.push_byte(d[(x & 15).to_u64()])
}

pub fn main() -> u8 {
    provide { std.os.Libc, Sys, std.os.ExitCleanup } {
        let orig = std.os.SockValue { bytes: [0; 128] }
        let have: i32 = std.os.Libc.ioctl(0, TCGETS, mut orig) ?? -1
        if have < 0 {
            out("not a tty\n")
            return 2
        }
        // before raw mode: it snapshots the tty; on a trap it puts termios back and writes these bytes
        let reg: i32 = std.os.ExitCleanup.register(1, "\x1b[?2004l\x1b[?1004l\x1b[?25h\x1b[0mCLEANED\r\n", 0, 0) ?? -1
        let set = sigset([SIGINT, SIGTERM, SIGWINCH])
        let old = SigSet { bits: [0; 16] }
        let _ = Sys.sigprocmask(0, set, mut old) ?? -1            // SIG_BLOCK = 0
        let sfd: i32 = Sys.signalfd(-1, set, 0x800 | 0x80000) ?? -1   // SFD_NONBLOCK | SFD_CLOEXEC
        let raw = raw_of(orig, false)
        let _ = std.os.Libc.ioctl(0, TCSETS, mut raw) ?? -1
        out("\x1b[?2004h\x1b[?1004h")
        let (r0, c0) = winsize()
        let frame = std.bytes.Bytes.new()
        frame.push_str("\x1b[?2026hREADY ")
        frame.push_u64(r0)
        frame.push_byte('x')
        frame.push_u64(c0)
        frame.push_str(" reg=")
        frame.push_i64(reg.to_i64())
        frame.push_str(" sfd=")
        frame.push_i64(sfd.to_i64())
        frame.push_str("\r\n\x1b[?2026l")
        out(frame)
        let code: u8 = 0
        let inb: Vec<u8> = Vec.filled(256, 0)
        loop {
            let fds: std.os.PollBatch = std.os.poll_batch(0, std.os.POLLIN)
            fds.items[1] = std.os.PollFd { fd: sfd, events: std.os.POLLIN, revents: 0 }
            let n: i32 = std.os.Libc.poll(mut fds, std.ffi.CNfds.from_u64(2), 700) ?? -1
            frame.clear()
            if n == 0 {
                frame.push_str("TICK\r\n")
            }
            if n > 0 && fds.items[1].revents != 0 {
                let si: Vec<u8> = Vec.filled(128, 0)             // struct signalfd_siginfo; ssi_signo is the u32 at 0
                let got: i64 = std.os.Libc.read(sfd, mut si.items.slice_mut(0, 128)) ?? -1
                if got == 128 {
                    let signo: u64 = si[0].to_u64()
                    if signo == SIGWINCH {
                        let (r, c) = winsize()
                        frame.push_str("WINCH ")
                        frame.push_u64(r)
                        frame.push_byte('x')
                        frame.push_u64(c)
                        frame.push_str("\r\n")
                    } else {
                        frame.push_str("SIGNAL ")
                        frame.push_u64(signo)
                        frame.push_str("\r\n")
                        code = (128 + signo).to_u8()
                        out(frame)
                        break
                    }
                }
            }
            if n > 0 && fds.items[0].revents != 0 {
                let got: i64 = std.os.Libc.read(0, mut inb.items.slice_mut(0, 256)) ?? -1
                if got <= 0 { break }
                frame.push_str("KEYS ")
                for i in 0..got.to_u64() {
                    hex(mut frame, inb[i])
                }
                frame.push_str("\r\n")
                if inb[0] == 'q' {
                    out(frame)
                    break
                }
                if inb[0] == 't' {                              // provoke a trap in raw mode
                    out(frame)
                    let z: Vec<u8> = []
                    let boom: u8 = z[got.to_u64()]
                    frame.push_byte(boom)
                }
            }
            out(frame)
        }
        let _ = std.os.Libc.ioctl(0, TCSETSW, mut orig) ?? -1
        out("\x1b[?2004l\x1b[?1004l\x1b[?25h\x1b[0m")
        let _ = std.os.ExitCleanup.clear()                       // normal exit: drop the registration, write nothing
        code
    }
}
```

Simpler read forms that also compile and run (`probes/tty-build/rd`): `let buf: [u8; 64] = [0; 64]` then `std.os.Libc.read(0, mut buf) ?? -1`, and `let v: Vec<u8> = Vec.filled(64, 0)` then `std.os.Libc.read(0, mut v) ?? -1`; write a prefix with `std.os.Libc.write(1, buf[0..n.to_u64()])`.

Signatures used (from `std/os.blood`, `std/sys/host.blood`):

```text
extern service std.os.Libc:
  fn read(fd: i32, mut buf: [u8]) -> i64 fails { std.os.Errno } = "read"
  fn write(fd: i32, buf: [u8]) -> i64 fails { std.os.Errno } = "write"
  fn writev(fd: i32, iov: [[u8]]) -> i64 fails { std.os.Errno } = "writev"
  fn ioctl(fd: i32, request: u64, ...mut value: std.os.SockValue) -> i32 fails { std.os.Errno } = "ioctl"
  fn poll(mut fds: std.os.PollBatch, nfds: std.ffi.CNfds, timeout_ms: i32) -> i32 fails { std.os.Errno } = "poll"
  fn fcntl(fd: i32, cmd: i32, ...arg: i32) -> i32 fails { std.os.Errno } = "fcntl"
std.os.SockValue { bytes: [u8; 128] }  (@repr(C), Copy)
  SockValue.load_u32_le(value, at) -> u32 / load_u64_le / put_u32_le(mut value, at, x) / put_u64_le
std.os.PollBatch { items: [std.os.PollFd; 16] }; std.os.PollFd { fd: i32, events: i16, revents: i16 }
std.os.poll_batch(fd: i32, events: i16) -> std.os.PollBatch     // slot 0 filled, the rest zero
std.os.POLLIN, std.os.POLLOUT, std.os.TIOCGWINSZ (0x5413 on Linux)
std.os.ExitCleanup (extern service; provide { std.os.ExitCleanup }):
  register(out_fd: i32, bytes: [u8], input_fd: i32, exclusive: i32) -> i32 fails { std.os.Errno }
  step(on: [u8], off: [u8]) -> i32      // writes `on`, prepends `off` to the registered inverse bytes
  finish() -> i32                       // runs the cleanup now and clears it
  clear() -> i32                        // drops it, writes nothing
std.sys.Tty (in std.sys.Host): winsize(fd: std.os.Fd) -> std.sys.Winsize{rows,cols,x_pixels,y_pixels: u16}
  raw_mode(fd) -> std.sys.TtyMode (cfmakeraw + TCSETSF)   restore(fd, mode)   // not awl's flags
```

A failing C call with `fails { std.os.Errno }`: `call() ?? -1` gives a default; `(try call()) ?? -1` is refused
(``[check] rejected type_mismatch: `??` needs an `Option`-shaped enum``). To see the errno:
`try { ... } catch { std.os.Errno { code } => ... }`.

### A.4 Proof through a pty (python `pty.fork`, `probes/tty-build/drive.py`)

`python3 drive.py ttyp/ttyp keys` (30x100 pty; sends `a`, `ESC[A`, a bracketed paste holding 0x03, 0x03, CR, UTF-8, a resize to 40x120, an SGR mouse report, `q`):

```text
lflag ECHO=0 ICANON=0 ISIG=0 OPOST=1 ICRNL=0          <- tcgetattr on the master while the probe runs
final ECHO=1 ICANON=1 ISIG=1 ICRNL=1                  <- after exit
status exit=0 sig=None
b'\x1b[?2004h\x1b[?1004h\x1b[?2026hREADY 30x100 sfd=3\r\r\n\x1b[?2026lTICK\r\r\nKEYS 61\r\r\nKEYS 1b5b41\r\r\n
KEYS 1b5b3230307e6869031b5b3230317e\r\r\nKEYS 03\r\r\nKEYS 0d\r\r\nKEYS c3a9e6bca2\r\r\nWINCH 40x120\r\r\n
KEYS 1b5b3c303b31303b354d\r\r\nTICK\r\r\nKEYS 71\r\r\n\x1b[?2004l\x1b[?1004l\x1b[?25h\x1b[0m'
```

(`\r\r\n` because the probe writes `\r\n` with OPOST on; Ctrl-C arrives as byte 03 with ISIG off; CR is not turned into LF; the poll timeout gives `TICK`.)

- `drive.py ttyp/ttyp term` (SIGTERM while raw): `SIGNAL 15`, terminal restored, `exit=143`.
- `drive.py ttyp/ttyp trap` (no ExitCleanup): output ends `blood trap: bounds_check in ttyp:ttyp.main at main.blood:140: index 1 out of bounds for len 0\r\nbacktrace:\r\n  #0 0x…`, `exit=101`, **terminal left raw** (`final ECHO=0 ICANON=0 ISIG=0 ICRNL=0`).
- `drive.py ttyp2/ttyp2 trap` (with `ExitCleanup.register`): `blood trap: bounds_check … \r\n\x1b[?2004l\x1b[?1004l\x1b[?25h\x1b[0mCLEANED\r\r\nbacktrace: …`, `exit=101`, `final ECHO=1 ICANON=1 ISIG=1 ICRNL=1`.
  `register` dups the two fds (the signalfd became fd 5 instead of 3) and must be called **before** raw mode (it snapshots termios with tcgetattr). With `clear()` on the normal path nothing extra is written.
- The aarch64 static musl build of the same probe passed the `keys` script under `qemu-aarch64-static`.
- strace of the musl build (`st.py`): `ioctl(0, TCGETS…)`, `rt_sigprocmask(SIG_BLOCK, [INT TERM WINCH])`, `signalfd4(-1, [INT TERM WINCH], 8, SFD_CLOEXEC|SFD_NONBLOCK) = 3`, `ioctl(0, TCSETS, {c_iflag=, c_oflag=…OPOST|ONLCR, c_lflag=ECHOE|ECHOK|ECHOCTL|ECHOKE})`, one `write(1, …)` per frame, `poll([{fd=0…},{fd=3…}], 2, 700)`, `read(0, "a", 256)`, `ioctl(0, TCSETSW…)`.

Things the Blood runtime does on its own at start (seen in strace): installs handlers for SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP, SIGABRT (the crash trace), and the static musl build reads `/proc/self/environ` in 512-byte reads on first use of the environment. It does not touch SIGINT/TERM/WINCH/PIPE.

UNVERIFIED: how `std.os.ExitCleanup`'s own signal hooks (`blood_term_on_signal`, `blood_term_on_sigcont`) behave for signals awl does not block (awl blocks INT, TERM, QUIT, HUP, PIPE, WINCH, CONT and reads them from signalfds, so they should never fire); SIGTSTP/`fg` behaviour with a registration active; `TIOCOUTQ` (0x5411) through `Libc.ioctl` (same call shape as `TIOCGWINSZ`, not run).

### A.5 Unicode width and graphemes

`std/unicode.blood` (namespace `std.text`), all allocation-free:

```text
std.text.next_grapheme(s: str, at: u64) -> u64            requires at < s.len && boundary
std.text.next_grapheme_bytes(bytes: [u8], at: u64) -> u64 (malformed byte = its own cluster)
std.text.prev_grapheme(s, at) -> u64 / prev_grapheme_bytes(bytes, at)
std.text.grapheme_count(s: str) -> u64
std.text.char_width(c: std.text.Char) -> u64              (Char is u32; 0, 1 or 2)
std.text.grapheme_width(g: str) -> u64
std.text.str_width(s: str) -> u64 / str_width_range(s, from, to)
std.text.decode_char(s: str, at: u64) -> std.text.Decoded { c, len }     s.chars() iterates u32
```

Measured (`probes/tty-build/uni`), against awl's `screen.cells` summed per code point:

| text | std `str_width` | std clusters (bytes:width) | awl cells per code point |
|---|---|---|---|
| `é` | 1 | 2:1 | 1 |
| `e` + U+0301 | 1 | 3:1 | 1,0 = 1 |
| `漢字` | 4 | 3:2 3:2 | 2,2 = 4 |
| 😀 | 2 | 4:2 | 2 |
| ✅ U+2705 | 2 | 3:2 | 2 |
| ⚠ U+26A0 | 1 | 3:1 | 1 |
| ⚠ + U+FE0F | 2 | 6:2 | 1,1 = 2 |
| 👨 ZWJ 👩 ZWJ 👧 | **2** | 18:2 | 2,0,2,0,2 = **6** |
| 🇩🇪 | 2 | 8:2 (`char_width` of each RI is 2) | 1,1 = 2 |
| 👍🏽 | 2 | 8:2 | 2,0 = 2 |
| `a` U+200B `b` | 2 | 1:1 3:0 1:1 | 1,0,1 = 2 |
| `─│✓→…` | 5 | | 5 |
| `a\tb\x1b[1m` | 5 (TAB and ESC count 0, `[1m` counts 3) | | awl handles tabs and escapes itself |

Conclusion: awl's wrap, selection and tests count per code point with its own table; port `screen.cells` (2 small range tables) and `fit.escape` as they are. Use `s.chars()` / `std.text.decode_char` for decoding. `std.text` is fine where awl has no opinion.

### A.6 pkg/terminal, pkg/tui, pkg/vt, pkg/ansi, pkg/pty: not for the port

- `pkg/terminal` `Host` owns entry and teardown and writes its own mode set: `\x1b[?1049h` unless inline, `\x1b[?25l`, `\x1b[?1004h`, `\x1b[?2004h`, `\x1b[?1003h` (any-motion mouse), `\x1b[?1006h`, `\x1b[?2048h` (in-band resize), then Kitty keyboard pushes, `?1016`, `?2031`, `?2027` and capability probes; its raw mode is cfmakeraw; it renders a cell grid through a diff encoder. awl's bytes (no Kitty protocol, `?1000h ?1002h ?1006h` only in full-screen mode, OPOST on, line-oriented inline redraw with `\x1b7`/`\x1b[J`, transcript replay on leaving full screen) cannot be produced through it, and tests/tui.py asserts on awl's bytes.
- `pkg/tui` is a retained widget toolkit on top of that Host: a different UI model.
- `pkg/vt` is a terminal emulator (`vt.Terminal.new(24, 80)`, `feed_str`, `row_text`): no use in the binary; it could replace the Python `screen()` emulator in Blood-side tests (UNVERIFIED, not tried).
- `pkg/ansi` (`sequence_end`, `strip_into`) overlaps `fit.escape`, but awl's rules differ in the corner cases its tests pin (an OSC ended by `\n`, a cut-off sequence); port awl's.
- `pkg/pty` spawns children behind a pty (has a C file): only relevant if awl ever runs tools in a pty.
- Worth copying from std: the `ExitCleanup` idea (A.3) and the `Attempt`/EINTR retry pattern in `std/sys/host.blood` (`std.os.interrupted(code)`).

Right call: one `tty` module holding `orig: std.os.SockValue`, the signal fds and the window size in a struct passed `mut`; frames built in `std.bytes.Bytes` and written with one `Libc.write`; awl's key parser, wrap, selection and renderer ported byte for byte.

## B. Build and tooling

### B.1 Package layout for ~40 modules in one package

Facts (verified in `probes/tty-build/ns`, `syn`):

- A package is a `package.blood` plus every `*.blood` file under `src:` (default: the package folder), **including subfolders**. There are no imports and no per-file module identity: a file's `namespace a.b` line decides the names it declares.
- Names from another namespace must be written **fully qualified**: `ns.a.one()`. A relative `a.one()` from `namespace ns.b` is refused: `[load] rejected unbound_name: a is not bound; did you mean …`.
- Several files may share one namespace; a free `priv fn` is callable by short name from every file of the same package **and** namespace (`src/a2.blood` calls `hidden()` from `src/a.blood`), and is invisible from another namespace (`ns.a.hidden()` from `ns.b`: `[load] rejected unbound_name: ns.a.hidden`). `priv fn Type.method` is file-local.
- Bare (unmarked) items are public today; write `pub` or `priv` on everything.
- Public names must be unique across packages, and dependencies claim namespaces `http`, `tls`, `diff`, `log`, `image`, `md`, `ui`, `tui`, `terminal`, `regex`, `git`, … So awl's module names need a root prefix.
- Tests: `test "title" { assert … }` in a sibling `foo_tests.blood` with the **same namespace** as `foo.blood` (it then reaches `priv fn`s). Test files are a separate batch that `blood build` skips.
- No mutable top-level state: `var x: u64 = 0`, `static …`, `let …` → `[load] rejected syntax_error: a top-level value is a const: const NAME: u64 = 1`; assigning to a const → `[check] rejected invalid_place`.

Recommended layout (one namespace per Zig file, so `ui.note(…)` in Zig becomes `awl.ui.note(…)`):

```text
package.blood          Package { name: "awl", version: "…", src: "src", entry: "awl.main", ffi: Ffi { symbols: ["signalfd", "sigprocmask", …] } }
blood-lint.json        {"allow":["unwired_export"]}    (during the port, see B.8)
src/main.blood         namespace awl        pub fn main() -> u8 { … }
src/sys.blood          namespace awl.sys
src/sys_tests.blood    namespace awl.sys
src/ui.blood           namespace awl.ui     (a 3,700-line Zig file can be split: ui.blood, ui_table.blood … all `namespace awl.ui`)
src/buildinfo.blood    namespace awl        pub const VERSION / COMMIT (generated, B.6)
```

`src: "src"` works (`blood check/test/build` from the package root; test targets are paths like `src/m07_tests.blood`).

### B.2 Speed (4 cores; warm = unchanged tree)

Synthetic `syn`: 40 modules + 40 test files, 4,886 lines, 280 tests, each module calling the previous one.
Synthetic `syn2`: same shape, 63,126 lines (40,806 non-test), 4,440 tests.

| Command | syn (4.9k lines) | syn2 (63k lines) |
|---|---|---|
| `blood check` cold | 0.56 s | 1.55 s |
| `blood check` warm / after a 1-line edit | 0.01 s / 0.04 s | – / 0.05 s |
| `blood test` cold (all tests) | 0.76 s | 9.28 s |
| `blood test` warm (all cached) | 0.01 s | – |
| `blood test` after editing a low module (m05) | 0.57 s (210 re-run, 70 cached) | 3.66 s (34 re-run) |
| `blood test src/m05_tests.blood` after an edit | 0.3–0.6 s | 0.83 s |
| `blood build -o BIN` (release) cold / after edit / warm | 0.68 s / 0.42 s / 0.01 s | 0.79 s / 0.36 s |
| `blood build --dev` | 0.20 s | 0.22 s |
| `blood lint` | 0.14 s | |
| `.blood` store size | 99 MB (142 MB after the parallel runs) | 222 MB |

`blood build` compiles only what `main` reaches (syn2's binary is 122 KB whatever the package size); `blood check` covers every definition; `blood test` checks the selected tests and what they reach.
A tree that fails to load is slow to say so when many names break: 13–17 s on syn2 with every cross-module name unbound.
A program that pulls in pkg/http + pkg/tls: first `blood check` 7.9 s, first release build 24 s (64 s CPU), each further target or CPU setting another 13–32 s, warm rebuild 0.03 s.

Test selection: `blood test` (all), `blood test FILE…`, `blood test -k TEXT`; a non-test file runs its sibling `*_tests.blood` plus 1-hop callers. `blood test` exits 2 when nothing matched or a request was refused, 0 on success. Result line: `ok listed=0 picked=7 executed=6 passed=7 failed=0 skipped=0 refused=0 cached=1`.

### B.3 Release build flags, size, static, cross

`blood build [ENTRY] [-o OUT] [--dev | --release] [--emit exe|dylib|cdylib|staticlib|ir] [--opt 0|1|2|3|s|z] [--lto off|thin|full] [--pgo …] [--asan|--tsan|--ubsan] [--symbols] [--target TRIPLE]`.
Release (optimized, stripped) is the default for `build`; `run` and `test` default to `--dev`. Overflow, bounds and division checks stay on in every mode.

Hello world sizes (bytes):

| flags | glibc dynamic (PIE) | `--target x86_64-unknown-linux-musl` (static) |
|---|---|---|
| default | 101,576 | 114,472 |
| `--opt s` | 58,328 | |
| `--opt z` | 57,552 | 87,112 |
| `--lto full` | 81,608 | |
| `--lto thin` | 84,104 | |
| `--opt z --lto full` | 51,496 | 80,920 |
| `--symbols` | 310,376 | |
| `--dev` | 294,584 | |

http+tls client (`probes/tty-build/hfetch`): 1,624,480 glibc; 1,682,672 static musl; 1,183,848 with `--opt z --lto full` (glibc); 1,767,696 static musl with `BLOOD_CPU=generic`. The Zig reference `/opt/awl-ref/awl` is 1,320,696 static.

Static binary: yes.

```sh
sudo apt-get install -y musl-dev                       # /usr/lib/x86_64-linux-musl/{crt1.o,crti.o,crtn.o,libc.a,libm.a}
BLOOD_CPU=generic blood build --target x86_64-unknown-linux-musl -o awl
# file: ELF 64-bit LSB executable, x86-64, statically linked, stripped
```

Without musl-dev: `missing musl CRT or static libc for x86_64-unknown-linux-musl: install musl-dev (Debian/Ubuntu) or set BLOOD_MUSL_SYSROOT to a musl sysroot containing usr/lib/x86_64-linux-musl/crt1.o and libc.a`.
musl targets are spelled as triples (no short name) and link `-static` executables only. The binary still uses libc (musl) — "no libc" as in the Zig build is not available.

Cross-build linux-aarch64 from x86_64, static (verified, ran under `qemu-aarch64-static`, including the pty probe):

```sh
curl -fsSLO http://ports.ubuntu.com/ubuntu-ports/pool/universe/m/musl/musl-dev_1.2.4-2_arm64.deb
mkdir -p musl-arm64 && dpkg-deb -x musl-dev_1.2.4-2_arm64.deb musl-arm64     # gives musl-arm64/usr/lib/aarch64-linux-musl/…
BLOOD_CPU=generic BLOOD_MUSL_SYSROOT=$PWD/musl-arm64 blood build --target aarch64-unknown-linux-musl -o awl-arm64
```

(On my machine `libgcc-13-dev-arm64-cross` and `libc6-dev-arm64-cross` were also installed; whether the musl link needs the former is UNVERIFIED.)
Dynamic glibc aarch64 (`--target linux-arm64`) needs `libc6-dev-arm64-cross libgcc-13-dev-arm64-cross` **and** `BLOOD_DIRECT_LD=0`; without that variable the link fails with `ld.lld-18: error: cannot open crtendS.o` / `unable to find library -lgcc`.

CPU baseline: by default x86-64 builds are `x86-64-v3` (AVX2; "the program won't start on older CPUs") and Linux arm64 builds need Armv8.2 + dot product. `BLOOD_CPU=generic` drops both; verified by disassembly (0 `ymm` instructions against 16,190 in the default http build). awl today runs on any x86-64, so release builds should set it.

### B.4 Startup time and memory (posix_spawn loop of 2,000 runs, `spawn.c`; no perf)

| binary | per run | child max RSS |
|---|---|---|
| `/bin/true` (glibc dynamic, for scale) | 1159 µs | 1320 KB |
| Blood hello, glibc dynamic | 1136 µs | 1456 KB |
| Blood hello, static musl | 234 µs | 848 KB |
| Blood http+tls client (returns at once), glibc / static musl | 1163 µs / 539 µs | 2504 KB / 1132 KB |
| `/opt/awl-ref/awl --version` (Zig, static) | 204 µs | 968 KB |

(Dynamic loading costs about 0.9 ms in this sandbox; compare the static rows.)
Idle RSS, process blocked reading stdin (`/proc/PID/status`, `rss.py`): http+tls client glibc `VmRSS 2172 kB, VmSize 4344 kB`; static musl `VmRSS 1076 kB, VmSize 1936 kB`; 1 thread. Runtime allocations are small `mmap`s (840 B, 64 KiB at start).

### B.5 Traps, failures, exit codes (`probes/tty-build/trapp`, release build)

| Cause | stderr | exit |
|---|---|---|
| `u8` overflow | `blood trap: integer_overflow in trapp:trapp.main at main.blood:24` + `backtrace:` + `  #0 0x…` lines | 101 |
| `assert` false | `blood trap: assertion_failed in trapp:trapp.main at main.blood:27` + backtrace | 101 |
| `/ 0` | `blood trap: division_by_zero in … at main.blood:33` + backtrace | 101 |
| `v[i]` out of range | `blood trap: bounds_check in ttyp:ttyp.main at main.blood:140: index 1 out of bounds for len 0` + backtrace | 101 |
| `s[0..2]` inside a UTF-8 sequence | `blood trap: utf8_boundary in … at main.blood:41` + a `hint:` line + backtrace | 101 |
| uncaught `fail Boom { why: "too big" }` from `main … fails { Boom }` | `blood failure: { why: too big }` | 1 |
| unbounded recursion | `blood crash: SIGSEGV (signal 11) addr=0x… (possible stack overflow)` + backtrace (`[... 1023 frames repeated ...]`), killed by SIGSEGV | 139 |
| `pub fn main() -> u8 { 7 }` | – | 7 |

Release backtraces are raw addresses; `--symbols` (or `--dev`) names frames: `#0 trapp_trapp.main (0x…)`, at 354 KB instead of 129 KB. File and line appear in release without `--symbols`.
`defer` does not run on a trap; only `std.os.ExitCleanup` (A.3) does. awl's Zig panic handler called `tui.restore()`; the equivalent is the registration.

### B.6 Version and git commit at build time

There is no build script, no `@embed`, no build-time env read (the compiler itself keeps `blood.BLOOD_VERSION` as a source const). Generate a source file before building (verified in `trapp`: prints `trapp 0.1.0 (864e9b7)`):

```sh
cat > src/buildinfo.blood <<EOF
namespace awl

/// Written by the build script; do not edit.
pub const VERSION: str = "$(sed -n 's/.*version: "\(.*\)".*/\1/p' package.blood)"
pub const COMMIT: str = "$(git rev-parse --short HEAD)"
EOF
blood build -o awl
```

The file must exist for the package to load at all (an unbound `awl.VERSION` refuses every check/test), so commit a default (`COMMIT: str = "dev"`) and let the release script overwrite it; the build cache keys on content, so a changed commit rebuilds only what reads it. `package.blood` has a `version:` field (tests/tui.py today reads the version from `build.zig.zon`; it would read `package.blood`).

### B.7 CRUCIAL: several blood processes in one project directory

Setup (`par.sh`): in `syn`, four loops each edit their own module (`m01`, `m11`, `m21`, `m31`) and run `blood test src/mNN_tests.blood`, while a fifth loop runs `blood check`; 40 iterations each.

**Shared default store (`.blood/store-main`):** 18 of 160 test runs failed with exit 2 and no test executed (5, 5, 5, 3 per worker; 2 of 15 each in a shorter run), all at the start of the run. Messages:

```text
query-v2 test scope=workspace
refused request: cannot locate retired K2 definitions without the accepted checkout catalog        (13x)
refused request: superseded K2 test selection                                                      (2x)
refused request: K2 form unavailable                                                               (1x)
the compiler query engine is unavailable / error: import: the compiler query engine is unavailable  (2x)
listed=0 picked=0 executed=0 passed=0 failed=0 skipped=0 refused=1
```

The concurrent `blood check` loop always exited 0. Slowest run 2.8 s (0.6 s alone). Afterwards `blood check` and a full `blood test` were fine (280 passed): no lasting corruption seen, but an exit code from a shared store cannot be trusted without a retry.

**One store per process (`blood --db /path/dbN test …`, or `BLOOD_DB=/path/dbN`), same source tree:** 160 of 160 test runs and 40 of 40 checks passed, slowest 1.6 s, wall time 20 s against 45 s shared. Cold store: first `blood --db NEW test src/m01_tests.blood` 0.47 s, full test 0.80 s, check 0.64 s, release build 0.74 s; 75–80 MB per store. `--db` is a global flag and goes before the verb. (Only `--db` was run; `$BLOOD_DB` is the documented equivalent, UNVERIFIED.)

**A broken file is shared by everyone, with or without `--db`** (the tree on disk is loaded whole):

- Syntax error in `src/m20.blood` → `blood test src/m05_tests.blood` (which does not reach m20): `root cause: 1 file failed to parse (13 unbound_name references hidden; may be downstream); fix the parse error first (pass --all-errors to show all)`, `refused=1`, exit 2. `blood check`, `blood check src/m05.blood` and `blood build`: exit 1.
- A reference to a name that does not exist yet (`syn.nope.missing(1)`) in one file → the same: `[load] rejected unbound_name`, every test refused (exit 2), check and build exit 1.
- A type error inside a function body (`pub fn broken() -> u64 { "x" }`) → only `blood check` (exit 1, `error: 1 definition(s) refused`) and tests that reach `broken`; other tests, even the same file's, pass.

So for parallel porting agents:

1. Give every agent its **own copy of the tree** (git worktree or `cp -r` without `.blood/`): its own store comes for free (0.5 s cold), and nobody else's half-written file can refuse its tests. Merge files back when they check.
2. If one tree must be shared: every process uses its own `--db DIR`, and a file only enters `src/` once it parses and names only things that exist. Park work in progress under a path the manifest excludes: `unloaded: ["src/wip"]` (a folder) or `unloaded: ["src/wip_*.blood"]` in `package.blood` — verified: with it, a file with a syntax error there no longer refuses `check`/`test`. Stubs for not-yet-ported functions must exist as real definitions.
3. Never run two blood processes on the default store of one directory and act on a single exit code.

### B.8 `blood lint` and a mechanical port

`blood lint [--fix [--dry-run]] [--dead] [NAME|FILE…]`; exits 1 when there is a **warning** (seen on `syn`), 0 for advice only. In a project with dependencies a bare `blood lint` also reports the dependencies' findings (pkg/http, pkg/tls): pass your files or folder. Suppress per repository with `blood-lint.json` at the manifest root: `{"allow":["rule_name", …]}` (verified with `unwired_export`).

Seen firing on probe code:

| Rule | Level | What triggers it in a port |
|---|---|---|
| `unwired_export` | warning | a `pub fn` that tests call but nothing reachable from `main` calls. 199 findings on `syn`. Every module ported before `main` reaches it trips this: allow it until the port is wired. |
| `unused_local` | warning | `let unused: u64 = 5` never read (prefix `_`). |
| `silent_catch` | warning | `f() catch { _ => 0 }`: a catch-all that drops the failure. Zig's `catch {}` / `catch 0` everywhere in awl maps to this. Name the error type: `catch { E { .. } => 0 }` did not warn. |
| `silent_try_discard` | advice | `let _ = try f()`. |
| `large_copy_struct` | advice | `@derive(Copy)` struct over 64 bytes (the 128-byte `SigSet`). |
| `unmarked_copy` | advice | a struct of plain values without `@derive(Copy)`. |

Other warning-level rules in `compiler/lint/types.blood` (not triggered here, UNVERIFIED in practice): `empty_catch_swallow`, `todo_left_in_prod`, `unused_closure_param`, `assertless_test` (a test with no `assert`/`?`/`check*`/`verify*`/`expect*` call), `conditional_assert`, `sleep_in_test`, `clone_in_loop`, `needless_clone`, `redundant_self_copy`, `is_and_fallthrough`, `duplicate_match_arm`, `unsafe_text_push_byte`, `unchecked_hash_mul` (a hash multiply that would trap: use `@overflow(wrap)` or `.wrapping_mul`), `blocking_sleep_in_task`, `irrefutable_let_assert`, `bare_interp_access` (`"$a.b"`), `derive_output_concat`. `ambient_libc` (use of `std.os.Libc`) is gated to `pkg/http/` and `pkg/ui/` paths and did not fire on the tty probe. In my lint probe `x.clone()` inside a `for` and a `// TODO` comment did not fire.

Refusals met while writing the probes: `(try f()) ?? d` is refused, write `f() ?? d`; top-level `var`/`static`/`let` are refused; a relative namespace path is refused; `std.text.Decoded` has fields `c` and `len` (not `char`). From the Blood docs, not re-tested here: `/* */` comments, `let mut`, `as` casts, char literals above 127 and stored closures are refused; integer `+ - *` trap on overflow (verified, B.5), so Zig's `+%` and `-|` need `wrapping_add`, explicit saturation or `@overflow(wrap)`; `s[a..b]` on a `str` traps off a UTF-8 boundary (verified, B.5): keep terminal bytes in `[u8]`/`std.bytes.Bytes`, as the probe does.

### B.9 CI: installing Blood in GitHub Actions

Release v0.0.19 has `blood-0.0.19-linux-x86_64.tar.gz` (sha256 `1ed9c1a2…b9c8`), `blood-0.0.19-linux-arm64.tar.gz` (`248d179c…1e90`, 123 MB), `blood-0.0.19-macos-arm64.tar.gz` and `SHA256SUMS.txt`. Verified here: `sh tools/install/install.sh --version 0.0.19 --root DIR` installs in 5 s (230 MB; `DIR/bin/blood`, `DIR/toolchains/v0.0.19/{blood,blood-dev,std-store/}`); the arm64 archive's `blood --version` runs under `qemu-aarch64-static -cpu max` (`blood 0.0.19 (#834b4810, store vintage #c0ae8ad1)`). The workflow itself is UNVERIFIED (not run on Actions; the `ubuntu-24.04-arm` label and the raw URL at the tag are assumptions):

```yaml
jobs:
  build:
    strategy:
      matrix:
        os: [ubuntu-24.04, ubuntu-24.04-arm]
    runs-on: ${{ matrix.os }}
    steps:
      - uses: actions/checkout@v4
      - name: Install Blood 0.0.19
        run: |
          curl -fsSL https://raw.githubusercontent.com/anomalyco/blood/v0.0.19/tools/install/install.sh -o install.sh
          sh install.sh --version 0.0.19
          echo "$HOME/.blood/bin" >> "$GITHUB_PATH"
      - name: Linker and musl
        run: sudo apt-get update && sudo apt-get install -y clang lld musl-dev
      - run: blood --version
      - run: blood check && blood test
      - run: BLOOD_CPU=generic blood build --target "$(uname -m)-unknown-linux-musl" -o awl
      - run: python3 tests/tui.py ./awl
```

Needs: Clang 16+ (`$BLOOD_CC` overrides), `ld.lld` (LTO and the direct link path), glibc 2.27+ on the host. The installer verifies SHA-256 and puts everything under `$HOME/.blood` (`--root`/`BLOOD_HOME` to move it; the toolchain auto-dispatch reads `$HOME/.blood`). Pin the compiler in the repo with `toolchain: "0.0.19"` in `package.blood` (`blood toolchain use 0.0.19`, UNVERIFIED); blood then downloads a missing version itself unless `BLOOD_TOOLCHAIN_AUTO=0`. A project with `.Blood` deps fetches them from GitHub at the release tag into `~/.cache/blood/pkgs` (`BLOOD_PKG_CACHE`) and needs `package.lock` committed (`blood pkg lock`). Cache candidates: `~/.blood/toolchains`, `~/.cache/blood`, and the project `.blood/` (75–220 MB).
On arm runners the default CPU target is Armv8.2 + dot product; set `BLOOD_CPU=generic` for a portable binary.

### B.10 What `blood new` writes

`blood new hello` creates `package.blood`, `main.blood` (a `greet()` + `main` + one test), `.gitattributes`, `.gitignore`, `AGENTS.md`:

```text
package.blood:   Package { name: "hello"  version: "0.1.0"  entry: "hello.main" }
.gitattributes:  * text=auto eol=lf
.gitignore:      .blood/   *.exe *.dll *.pdb *.lib *.exp *.o *.obj   /hello
AGENTS.md:       This is a Blood package (`package.blood` + `.blood` files).
                 Run `blood guide` for syntax/laws, `blood guide std` for typed stdlib signatures, and `blood guide list` for all topics.
                 Run `blood check` and `blood test` after edits (both auto-sync disk).
```

Must be gitignored: `.blood/` (the store: `store-main/{k2,k2-cache,k2-objects,k2-runs,k2-tests,k2-verdicts,test-runs}`, and `.blood/pkgs/` for fetched dependencies), the built binary (`/awl`), any `--db` directories kept inside the tree. Must be committed: `package.blood`, `package.lock` (written by `blood pkg lock` once there are deps), `blood-lint.json`, `.gitattributes`.
`blood new` flags: `[PATH] [--name PKG] [--lib | --workspace]`. `blood new` overwrote nothing of awl's: awl's own `AGENTS.md` rules (the push check, no attribution lines, commit only when asked) stay the project's.

### B.11 Adding a dependency (as done for hfetch)

`blood pkg add http` changes nothing and prints what to paste (`pkg: authority approval required (no files modified)`):

```blood
Package {
    name: "hfetch"
    version: "0.1.0"
    entry: "hfetch.main"
    deps: [
        Dep { name: "http", source: .Blood, caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }
    ]
    grants: [
        Grant { via: ["http", "schedule"], caps: [.Clock] }
        Grant { via: ["http", "tls"], caps: [.Fs] }
        Grant { via: ["http", "tls.io"], caps: [.Fs, .Net] }
    ]
}
```

then `blood pkg lock` (`pkg: 4 verified dependencies`, 1 s, writes `package.lock`). The client compiled and built; a live request could not be made here (`error: GET https://example.com/: dns example.com: no address found` — this sandbox has no direct DNS; `http://` is refused by default with `http is not allowed`).

## Blockers and gaps (summary)

1. No "no libc" build: static means static musl. Size and startup are in awl's range (B.3, B.4).
2. No mutable globals: awl's file-level state must be restructured into structs passed `mut`.
3. `std.sys.Signals` lacks SIGWINCH and SIGCONT; `std.sys.Tty.raw_mode` is cfmakeraw. Both solved with `std.os.Libc.ioctl` and a small `extern service` (A.3), at the price of an `ffi` block in the manifest.
4. A trap skips `defer`; terminal restore on a trap needs `std.os.ExitCleanup` (verified for traps; its interplay with job control is UNVERIFIED).
5. Concurrent blood processes on one store give spurious refusals; one unparsable or unbound-name file refuses the whole tree (B.7).
6. Default CPU baseline is AVX2 / Armv8.2: set `BLOOD_CPU=generic`.
7. Dynamic glibc aarch64 cross link fails without `BLOOD_DIRECT_LD=0`; the musl aarch64 sysroot has to be unpacked by hand.
8. Could not exercise HTTPS from this sandbox (no DNS), so the http+tls numbers are build, size, startup and RSS only.
