# CONVENTIONS: porting awl from Zig to Blood

This is the one document a port agent needs besides the Zig source of its module. It says what
is decided, what exists already, and how each Zig idiom of this codebase is written in Blood.
Everything in it was compiled and run with Blood 0.0.19 on x86_64 Linux unless a line says
"not verified". The language itself is described in
`/tmp/claude-0/s/888852506525/scratchpad/port/blood-lang.md` (read sections 0, 5, 17 and 18 of
it once); this file wins where the two differ, because it is newer and specific to awl.

Paths: the home tree is `/home/user/awl`. Zig sources are `src/*.zig` there (never edit them, nor
`tests/`). The reference binary is `/opt/awl-ref/awl`.

    export PATH="$HOME/.blood/bin:$PATH"

## 0. Rules that are not negotiable

- Never commit, push or touch git state. Never edit a `.zig` file or anything under `tests/`.
- Work in your own box (section 2), land only files that are yours.
- Fidelity is byte for byte: every message, every escape sequence, every JSON key order, every
  exit code is what the Zig program writes. When Blood forces a difference, write it down in
  the file's header comment and in your report.
- Honesty: report what you ran and what it printed. `blood test` green is not `blood check`
  green (section 12).
- A literal port first. Do not improve, reorder or merge functions: the Zig tests are ported
  next to the code and must pass unchanged in meaning.

## 1. What exists (the foundation)

| File | Namespace | What |
|---|---|---|
| `package.blood` | | one package `awl`, `src: "src"`, entry `awl.main.main`, C shim `src/shim.c` |
| `src/shim.c` | | errno, argv/environ, execve blobs, flag translation, the panic contract (section 9) |
| `src/os.blood` | `awl.os` | the libc binding: structs, constants, `extern service L`, bundle `Os` |
| `src/sys.blood` | `awl.sys` | port of sys.zig |
| `src/buf.blood` | `awl.buf` | port of buf.zig: `Buf`, `print`, `escape`, `str_` |
| `src/err.blood` | `awl.err` | the one error type |
| `src/app.blood` | `awl.app` | `App`: one `State` per module |
| `src/hooks.blood` | `awl.hooks` | every stored function pointer, as a tag + dispatcher |
| `src/zig.blood` | `awl.zig` | std.mem / std.fmt.parseInt / std.ascii as awl uses them |
| `src/testing.blood` | `awl.testing` | temp folders and files for tests |
| `src/main.blood` | `awl.main` | real `main`: `--version`, `-h`, argument errors; `run` is a stub |
| `src/buildinfo.blood` | `awl.build_options` | GENERATED (`version`, `commit`, `no_skills`, `no_todo`); gitignored |
| `src/<mod>.blood` | `awl.<mod>` | a STUB for each of the 34 other modules (section 3) |
| `src/*_tests.blood` | same as the module | tests |
| `scripts/build-blood.sh` | | build (section 13) |
| `scripts/blood-test.sh` | | `blood check` + `blood test` |
| `scripts/portbox.sh` | | private working copies and landing (section 2) |

State on the day this was written: `blood check` clean, 46 tests pass (buf 12, err 2, os 11,
sys 14, zig 7; run `scripts/blood-test.sh` for today's number), static binary 142 KB,
`blood-out/awl --version` and `-h` byte-identical to the reference.

## 2. The working loop: portbox

One file that does not parse, or one name that does not exist yet, refuses EVERY check, test and
build of a tree. So nobody edits the home tree directly.

    cd /home/user/awl
    BOX=$(scripts/portbox.sh mylabel)      # make or refresh /tmp/claude-0/s/888852506525/scratchpad/work/mylabel
    cd "$BOX"                              # a full copy of package.blood, src/*.blood, src/*.c, scripts/
    ... edit src/foo.blood, src/foo_tests.blood ...
    blood check                            # 0.4 s for the whole tree
    blood test src/foo.blood               # the tests of that module (its foo_tests.blood sibling)
    blood test -k "name of one test"
    cd /home/user/awl && scripts/portbox.sh --land mylabel src/foo.blood src/foo_tests.blood

- The box has its own compiler store (`BOX/.blood`), so boxes never contend. If you must run two
  `blood` processes in ONE tree at the same time, give each its own store: `blood --db DIR check`,
  or `BLOOD_DB=DIR scripts/blood-test.sh` (the scripts pass it on). Whether one store survives two
  concurrent writers was not verified; do not find out.
- The Zig sources are not in the box: read them in `/home/user/awl/src/`.
- Refresh (`scripts/portbox.sh mylabel` again) pulls what others landed: a file you did not
  touch follows the home tree; a file you changed is kept; a file changed on both sides is
  reported (`changed here AND in the home tree`).
- `--land` checks (1) the home copy of each named file is the one your box last saw, (2) `blood
  check` passes in the box, (3) `blood check` passes in a staging copy of the HOME tree with your
  files put in (so a half-landed change is refused: `with these files the HOME tree fails blood
  check`). Landings are serialised by a lock directory. It does not run tests: you do, before.
- After a both-sides conflict: merge the home copy's changes into your copy by hand, then
  `scripts/portbox.sh --merged mylabel src/foo.blood`, then land.
- `scripts/portbox.sh --diff mylabel` lists files that differ from the home tree.
- You will need to touch shared files: `src/hooks.blood` (a new hook target), `src/err.blood` (a
  new error name), `src/os.blood` (a missing syscall or constant), `src/zig.blood` (a missing
  helper), another module's stub (a signature you call). Keep such edits small and additive,
  land them early and separately, refresh often.

All of the above was exercised: land, refuse on a broken box, refuse on a home-side change,
refuse a half-landed pair, deleted-in-home handling.

## 3. Modules, names, stubs

- One Zig file `src/foo.zig` is one Blood file `src/foo.blood` with `namespace awl.foo`, and its
  tests are `src/foo_tests.blood` with the SAME namespace (so tests reach `priv` items).
  There are no imports: write `awl.tools.mode_name(..)` in full. Cycles between namespaces are fine.
- Names are mechanical so that nobody has to ask: `fooBar` -> `foo_bar`; `FooBar` types stay
  `FooBar`; `SCREAMING` and lower-case constants stay as they are (`tick_ms`); an enum's tags keep
  the Zig spelling (`.yes`, `.no`, even lower-case), because `@tagName` is printed in places.
  A name that is a Blood keyword or a built-in type gets a trailing underscore: `str` ->
  `str_`, `in` -> `in_`, `unreachable` -> `unreachable_`, `type` -> `type_`, `match` -> `match_`,
  `move` -> `move_`, `fn` -> `fn_`. Zig's `self` is the receiver's short name (`b: Buf`, `it`).
- File-private `fn` is `priv fn`; `pub fn` stays `pub fn`. A Zig `pub` that only tests use stays `pub`.
- A stub is `pub struct State {}` + `pub fn new_state() -> State` (+ the few signatures other
  modules already call: `awl.tools.Answer`, `awl.agent.session_start`, the `awl.tui.*` hook
  targets, ...). The port REPLACES the stub file. Keep `State`, `new_state` and those signatures.
- When you need a function of a module that is still a stub, add the signature to that stub
  with a body that does the least possible thing (`{}` or a constant), mark it `// STUB`, and
  land it. The real port of that module keeps the signature.

## 4. State: `App` and `mut a`

Blood has no mutable globals. Every file-level `var x` of `src/foo.zig` is the field `x` of
`awl.foo.State`, and all states hang off `awl.app.App`. Zig's `foo.x` is `a.foo.x`.

    // Zig (session.zig)                         // Blood (session.blood)
    pub var path: []const u8 = "";               pub struct State {
    var fd: i32 = -1;                                pub path: Vec<u8>
                                                     pub fd: i32 = -1
                                                 }
                                                 pub fn new_state() -> State { State { path: [] } }

- A function that writes any state takes `mut a: awl.app.App` as its FIRST parameter and is
  called `f(mut a, ..)`. One that only reads takes `a: awl.app.App`. One that touches no state
  takes neither (keep such functions free of `a`: they are the easy ones to test).
- `State` fields are `pub` (other modules and tests read them, as in Zig). A file-private Zig
  variable becomes a `pub` field all the same; privacy by convention.
- `new_state()` must allocate nothing and open nothing: `Buf.init(cap)`, `[]`, `-1`, `.None`.
  A `[N]u8` file-level buffer becomes `Vec<u8>` (empty, grown on first use) unless N is small;
  a big fixed array in `State` would make every `App.new()` in every test pay for it.
- A Zig `var x: T = undefined;` initialised by an `init()` keeps its `init(mut a)`.
- A function-local `static`-like `const S = struct { var n: u32 = 0; };` is a `State` field too.
- A constant table stays a top-level `pub const T: [Row; N] = [...]`.

Measured (probe `/tmp/claude-0/s/888852506525/scratchpad/probes/foundation/g`, tests g1..g5):

1. The re-entrant chain `agent.run(mut a) -> http.wait_for(mut a) -> awl.sys.maybe_tick ->
   awl.hooks.tick -> ui.tick -> tui.key -> dash.tick -> http.wait_for (again)`, each level
   writing its own `a.<mod>` fields, compiles as written and behaves like the Zig one
   (`in_tick` stops the second tick). Re-entrancy needs no special form.
2. A forked child may write its copy of `a` freely and leave through `awl.os.L.exit_now`; the
   parent's `a` is untouched (g4).
3. `App.new()` costs 137 ns and no memory growth over 1000 constructions in a dev-build test (g5);
   no fd is opened. Tests make their own: `let a = awl.app.App.new()`.
4. Startup of the static binary with the full App constructed, 2000 runs of `--version`
   (`posix_spawn`, output to /dev/null): Blood 400 us and 716 KB peak RSS against the Zig
   binary's 213 us and 680 KB with a 200-variable environment; 195 us against 166 us with an
   empty environment (the Blood runtime reads /proc/self/environ at start, 512 bytes a read).
   The dev build: 1.3 ms, 1.8 MB.

### 4.1 Views into the App (the one real trap of this design)

A `[u8]` got from state (`a.session.buf.items()`, `a.sys.envp[i]`, a `Vec` element) is a VIEW: it
borrows the thing it came from. The compiler follows borrows per field and THROUGH calls: a
call `f(mut a)` is refused while a view is live if anything `f` can reach writes the field
the view came from. Three consequences:

- Refused today, obviously (the callee writes the viewed field):

      let v = a.session.buf.items()
      session_note(mut a, "x")          // writes a.session.buf
      v.len()
      // [access] rejected live_view: cannot mutate or move `a` while view `v` borrows it
      // (borrowed at expr 1) — finish using `v` first or `.clone()` it

- Accepted today, refused tomorrow: the same code with a callee that does not write the field
  compiles. It stops compiling the day somebody adds a write to that field anywhere below the
  call, however deep; with a hook dispatch (`awl.sys.maybe_tick`, every wait, `awl.hooks.*`)
  "below" is most of the program. In the probe, one line added to `awl.tui.pump` broke a
  function three modules away. So: DO NOT rely on it. Hold no view into `a` across a call that
  takes `mut a`, except a view of a field that is written only at startup (`a.sys.envp`).
- What you pass decides how much is borrowed. `awl.sys.getenv(a, "HOME")` borrows all of `a`;
  a helper taking `s: awl.sys.State` borrows all of `a.sys`; `awl.sys.getenv_in(a.sys.envp,
  "HOME")` borrows only the list, and its result may be held across `mut a` calls. Prefer
  passing the narrowest thing.

Other diagnostics of the family:

      for m in a.agent.messages { n += agent_run(mut a, 0) }     // callee pushes to messages
      // [access] rejected aliased_loop_source: cannot mutate `a` while iterating over it
      // — collect edits or iterate over a `.clone()`

      let v = a.session.buf.items();  a.session.buf.add(v)       // read and write one Buf
      // [access] rejected call_aliases: call mutably borrows `a` while another argument also
      // uses it — hoist one argument into a `let` before the call

The rewrites, in order of preference (all in the probe, all pass):

| Rewrite | Code | Use when |
|---|---|---|
| value first | `let n = a.session.buf.len(); let hit = awl.zig.starts_with(a.session.buf.items(), "x"); f(mut a)` | you only need a fact about the view |
| disjoint field, direct | `let v = a.session.buf.items(); a.ui.out.add(v)` | the write is one statement on another field |
| pass the sub-state | `let v = a.session.buf.items(); ui_add(mut a.ui, v)` or `out_add(mut a.ui.out, v)` | the callee needs one module's state (give it a `mut s: awl.ui.State` or `mut out: Buf` parameter) |
| indices | pass `from, to` and let the callee slice `a.session.buf.items()[from..to]` itself | the callee needs the App AND the bytes |
| copy out | `let v: Vec<u8> = a.session.buf.items().to_vec(); f(mut a, v)` | small text; the honest default when in doubt |
| take, put back | `let b = std.mem.replace(mut a.session.buf, awl.buf.Buf.init(0)); f(mut a, b.items()); a.session.buf = move b` | big buffer, and the callee must NOT need `a.session.buf` meanwhile (it sees an empty one) |

For "iterate a list in `a` and call something with `mut a`":

    for m in a.agent.messages { a.ui.out.add(m.text) }                 // direct write of another field: fine
    for m in a.agent.messages { ui_add(mut a.ui, m.text) }             // sub-state: fine
    let i: u64 = 0                                                     // index + clone: always fine
    while i < a.agent.messages.len() {
        let t = a.agent.messages[i].text.clone()
        session_note(mut a, t)
        i += 1
    }
    let msgs = std.mem.take(mut a.agent.messages)                      // take + put back: no copy,
    for m in msgs { session_note(mut a, m.text) }                      // but the callee sees an empty list
    a.agent.messages = move msgs

The refused forms with their full diagnostics are in
`/tmp/claude-0/s/888852506525/scratchpad/probes/foundation/g/refused.blood.txt`.

### 4.2 Zig slices stored in state

Zig stores `[]const u8` slices that point into long-lived buffers (`session.path`, a model
name, a slice of the request buffer). In `State` such a field is an OWNER (`Vec<u8>`), set with
`.to_vec()`; or, when it is a slice of another state buffer, a pair of indices (`awl.zig.Span`)
into that buffer. A struct that lives only inside one function may hold views (`[u8]` fields).
`?[]const u8` is `Option<Vec<u8>>`; read it as a view with
`if c.model is .Some(m) { m } else { awl.zig.b("default") }`.

## 5. Hooks (stored function pointers)

A stored `*const fn` cannot take the App or reach the OS in Blood, so every hook VARIABLE of
the Zig program holds an enum tag, and the call goes through `awl.hooks`:

    Zig:   sys.tick = &pump;                     Blood: a.sys.tick = .TuiPump
    Zig:   sys.tick = null;                      Blood: a.sys.tick = .None
    Zig:   if (tick) |f| f();                    Blood: awl.hooks.tick(mut a, a.sys.tick)
    Zig:   const f = tools.ask orelse return x;  Blood: if a.tools.ask == .None { return x }
           switch (f()) { ... }                         match awl.hooks.ask(mut a, a.tools.ask) { ... }

Existing: `Tick Event Settle Quit Resized Ask Steer SessionStart SessionLost UiHook PromptRows
WrapOut`. The tag lives where the Zig variable lived. A new target is a new variant plus an arm
in its dispatcher (the target function goes into its own module, a stub if need be). Test
doubles are variants too: `.Count` bumps `a.hooks.count`, `Ask.Fixed(answer)`, `Steer.Fixed`
hands out `a.hooks.steer_text` once, `WrapOut.Capture` appends to `a.hooks.captured`.

A function-pointer PARAMETER (not stored: `undo.eachEntry(dir, f)`, `sandbox.sweepOps(report)`,
`agents.poll(events, each)`, `dash.Next`) is a closure parameter that is handed the App back,
so that the closure captures no `a`:

    pub fn each_entry(mut a: awl.app.App, names: [str], f: (mut awl.app.App, u64, [u8]) -> ()) needs { awl.os.Os } {
        for i in 0..names.len() { f(mut a, i, names[i]) }
    }
    each_entry(mut a, ["ab", "cde"]) { mut x, i, name =>
        x.ui.out.add(name)
        total += i + name.len()          // locals of the caller may be captured and written
    }

A failing closure parameter needs a generic row: `f: (mut awl.app.App, u64) -> () fails E) fails E`
(writing the concrete type there is refused: `syntax_error: a closure type forwards \`fails E\``).
A pure predicate (`redact.zig`'s `ok: *const fn (u8) bool`) is a plain `fn(u8) -> bool` value and
may be stored in a struct: `Tok { min: 3, ok: awl.zig.is_digit }`; call it through a local
(`let f = t.ok; f(c)`).

## 6. Errors

One error type: `awl.err.Err { e: E }`, `E` an enum of every Zig error name awl uses (plus the
std.crypto / TLS names), spelled as in Zig. A fallible function is `fails { awl.err.Err }`,
never anything else. A new name goes into `E` AND `awl.err.name` (land it at once).

| Zig | Blood |
|---|---|
| `return error.NotFound;` | `fail awl.err.Err { e: .NotFound }` |
| `try f()` | `f()?` (also needed on a TAIL call: `g(x)?` as the last expression) |
| `f() catch return null;` | `f() ?? return .None` |
| `const x = f() catch return;` | `let x = f() ?? return` |
| `f() catch {};` | `let _ = try f()` |
| `f() catch 0` | `f() ?? 0` |
| `f() catch \|e\| switch (e) { error.NotFound => 0, else => return e }` | `f() catch { awl.err.Err { e } => if e == .NotFound { 0 } else { fail awl.err.Err { e } } }` |
| `if (f()) \|v\| a(v) else \|e\| b(e)` | `let r = try f()` then `match r { .Ok(v) => a(v), .Err(x) => b(x.e) }` (`match try f() {` does not parse) |
| `@errorName(e)` | `awl.err.name(e)` |
| `errdefer x.close();` / `defer` | the same words; order of execution as in Zig (verified: `o k d` / `o e d`) |
| `x orelse return` / `orelse continue` / `orelse break` | `x ?? return` / `?? continue` / `?? break` |
| `x orelse y` / `x.?` | `x ?? y` / `let .Some(v) = x else { awl.sys.unreachable_() }` |
| `if (opt) \|v\| {..} else {..}` | `if opt is .Some(v) { .. } else { .. }` |
| `while (it.next()) \|v\|` | `while it.next() is .Some(v) { }` |
| `error.SkipZigTest` | `return` from the test |

`try f()` gives a `Result`; compare it with `r.is_err()` / `r == .Err(awl.err.Err { e: .Cancel })`
(the second only when the Ok type has `Eq`: for `()` it is refused with `trait_impl: no impl of
the required trait for \`()\``).

Syscall errors. `awl.os.L` ops return the RAW C result (negative on failure), not `fails`:

    Zig:   const rc = linux.read(fd, p, n);                Blood: let rc = awl.os.L.read(fd, mut buf)
           switch (linux.errno(rc)) { .SUCCESS .. .INTR .. .AGAIN }   let e = awl.os.e(rc)   // 0 or errno; call it straight after
                                                                  if e == awl.os.EINTR { continue }
    Zig:   _ = try sys.check(linux.openat(...));           Blood: let fd = awl.sys.check32(awl.os.L.openat(..))?
    Zig:   sys.last_errno                                  Blood: awl.sys.last_errno()
    Zig:   @tagName(linux.errno(rc))                       Blood: awl.os.errno_name(e)

`awl.sys.check` maps as sys.zig does: EINTR `.Interrupted`, ENOENT `.NotFound`, EEXIST `.Exists`,
EACCES and EPERM `.Access`, the rest `.Sys`. An op returning `i32` (fd, pid, 0) uses `check32` /
`e32`; one returning `i64` (read, write, lseek) uses `check` / `e`.

## 7. Effects

- Everything that reaches the OS carries `needs { awl.os.Os }` (the bundle `{ awl.os.L,
  std.os.ExitCleanup }`). Nothing else: no `std.sys.*` service, no `std.fs`, no `std.net`,
  no `std.time` in awl code. A pure function carries no `needs` (keep them pure: parsers,
  formatters, wrap, lex, diff).
- `provide { awl.os.Os } { .. }` appears in exactly two kinds of place: `awl.main.main` and
  tests.

      test "pipe round trip" {
          provide { awl.os.Os } {
              let a = awl.app.App.new()
              let p = awl.sys.pipe(awl.os.O_CLOEXEC)?
              awl.sys.write_all(p.w, "hi")?
              ...
          }
      }

  Inside a test `?` fails the test; no `fails` row is needed.
- The row order is `-> T needs { awl.os.Os } fails { awl.err.Err }`.
- The compiler tells you when a `needs` is missing; add it up the call chain.

## 8. noreturn

Blood has no `noreturn`/never type. `awl.sys.exit(code)` and `awl.sys.panic(msg)` never return
but are typed `()`. Where Zig relies on noreturn in expression position:

    Zig:   const v = opt orelse sys.exit(2);              Blood: let v = opt ?? awl.sys.exit_as(2)
    Zig:   const x = f() catch @panic("mmap");            Blood: let x = f() ?? awl.sys.panic_as("mmap")
    Zig:   else => unreachable,                           Blood: _ => awl.sys.unreachable_()
    Zig:   sys.exit(1);  (last statement of a fn that returns T)
    Blood: return awl.sys.exit_as(1)

`exit_as<T>`, `panic_as<T>`, `unreachable_<T>` are generic in their result; the type is inferred.
In statement position use plain `awl.sys.exit(1)` and, if the function must still yield a
value for the checker, follow it with `return awl.sys.exit_as(1)` instead. `assert cond` is
fine for Zig's `std.debug.assert` (a trap: section 9). In a forked child use
`awl.os.L.exit_now(code)` (`linux.exit_group`), as the Zig code does.

## 9. Panics and traps (measured on the static and the dev build)

The contract of the Zig release build is "terminal put back, one line `awl: panic: <msg>`,
exit 134". What the Blood build does:

| Event | stderr | exit |
|---|---|---|
| `awl.sys.panic("mmap")`, `panic_as`, `unreachable_` | `awl: panic: mmap` | 134 |
| index out of bounds, `assert`, integer overflow, division by zero | `awl: panic: bounds_check in awl:awl.main.real_main at src/main.blood:147: index 1 out of bounds for len 0` (one line; the trap's kind, place and detail are the message) | 134 |
| out of memory (`ulimit -v`) inside the runtime | `awl: panic: arena_out_of_memory in ...` | 134 |
| unbounded recursion (stack overflow) | nothing | 139 (SIGSEGV); terminal NOT restored |
| `awl.sys.exit(n)` | nothing | n; terminal not touched (as Zig) |

How: `src/shim.c` overrides three libc symbols the Blood runtime calls on a trap: `getenv`
(answers `BLOOD_BACKTRACE=0`), `dprintf` (rewrites the leading `blood trap: ` to `awl: panic: `
and drops the lines after the first) and `_exit` (101 after a trap becomes 134).

The terminal: the TUI calls `awl.sys.term_guard(inverse_bytes)` when it enters raw mode and
`awl.sys.term_unguard()` when it leaves. It saves the tty's termios and registers `inverse`
with `std.os.ExitCleanup`. Verified under a pty: after a trap the termios are back
(ECHO and ICANON on) and `inverse` was written. Order differs: on a TRAP the panic line comes
first and `inverse` after it; on `awl.sys.panic` `inverse` comes first, as in Zig.

Not achieved / open:
- A trap message is not a fixed text. `tests/check.sh` wants exactly `awl: panic: mmap` from
  `awl -p hi` under `ulimit -v` of about 896 KB over the binary's needs; today the binary starts
  under that limit and runs on. The main port has to reserve address space at startup the way
  main.zig does and call `awl.sys.panic("mmap")` when that fails.
- `readelf -lW blood-out/awl | grep GNU_EH_FRAME` finds one program header (check.sh wants
  none). `ld_flags: ["-Wl,--no-eh-frame-hdr"]` is refused by package.blood ("not allowed in
  'ld_flags'"); `objcopy -R .eh_frame_hdr -R .eh_frame` removes the sections but the header stays.
- Overflow traps: Zig release builds wrap silently where Blood traps. Port `+%`, `-%`, `*%`
  as wrapping calls (section 11) and keep plain `+` where Zig used plain `+`.

## 10. API reference

### 10.1 awl.os

Raw binding. Ops are `awl.os.L.<name>`; each returns the C result unchanged. Constants carry the
x86_64 values; the four `O_*` bits and the syscall numbers that differ on aarch64 are translated
in the shim at compile time, so awl code never switches on the CPU. `awl.os.is_x86_64()` exists
for the seccomp tables of sandbox.zig only. A `@ptr path: [u8]` parameter needs a NUL-terminated
buffer: `awl.sys.zs(path)` or `awl.sys.z(mut buf, path)`.

Structs: `Timespec { sec, nsec }`; `Pipe { r, w }` (`Pipe.none()`); `PollFd { fd, events,
revents }` (`PollFd.in_(fd)`); `SigSet` (`.empty()`, `.add(sig)`, `.has(sig)`, `SigSet.of([..])`);
`Winsize { row, col, xpixel, ypixel }` (`.zero()`); `Termios { iflag, oflag, cflag, lflag, line,
cc: [u8; 19], .. }` (`.zero()`; kernel layout, for TCGETS/TCSETS); `Statx` (`.zero()`; `mode`,
`size`, `mtime`, ... as linux.Statx); `SockAddrIn` (`SockAddrIn.v4(ip, port)`); `SockAddrUn`
(`SockAddrUn.of(path)`); `Rlimit { cur, max }`; `Utsname` (`.zero()`); `SigInfo` (`.zero()`);
`SockFilter { code, jt, jf, k }`.

Helpers:

    S_ISDIR(mode: u16) -> bool      S_ISREG  S_ISLNK  S_ISCHR  S_ISSOCK
    WIFEXITED(status: i32) -> bool  WEXITSTATUS(status) -> i32  WIFSIGNALED(status) -> bool  WTERMSIG(status) -> i32
    ssi_signo(buf: [u8], at: u64) -> u32                      signo of the signalfd record at `at` (128 bytes each)
    inotify_wd(buf, at) -> i32   inotify_mask(buf, at) -> u32   inotify_cookie(buf, at) -> u32
    inotify_len(buf, at) -> u64  inotify_name(buf, at) -> [u8]  one inotify event at `at` (next: at + 16 + len)
    dirent_ino(buf, at) -> u64   dirent_reclen(buf, at) -> u64  dirent_type(buf, at) -> u8  dirent_name(buf, at) -> [u8]
    cstr(b: [u8]) -> [u8]                                     std.mem.sliceTo(b, 0)
    e(rc: i64) -> i32 needs { Os }                            linux.errno(rc): 0 or errno; call straight after the op
    e32(rc: i32) -> i32 needs { Os }                          the same for an i32 result
    is_x86_64() -> bool needs { Os }                          builtin.cpu.arch == .x86_64
    errno_name(e: i32) -> str                                 @tagName(linux.E): "NOENT", "NOSPC", ...

Ops (`L.`), grouped. `...` before a parameter marks where C's variadic part starts.

    process    errno() -> i32   errno_set(e)   last_errno() -> i32   last_errno_set(e)
               argc() -> i32   arg_len(i) -> i64   arg(i, mut buf) -> i64   arg_blank(i)
               env_count() -> i32   env_len(i) -> i64   env(i, mut buf) -> i64
               page_size() -> i64   getpid() -> i32   getppid() -> i32   getuid() -> u32   getgid() -> u32
               fork() -> i32
               execve(@ptr path, argv: [u8], envp: [u8]) -> i32      argv/envp: blobs of NUL-terminated strings (awl.sys.Args)
               execve_env(@ptr path, argv: [u8]) -> i32              with the environment the process was started with
               wait4(pid, mut status: i32, options: i32, rusage: u64) -> i32
               waitid(idtype: i32, id: u32, mut info: SigInfo, options: i32) -> i32
               kill(pid, sig) -> i32   setsid() -> i32   setpgid(pid, pgid) -> i32
               exit_now(code: i32)                                   exit_group; forked children only
               prctl(opt: i32, ...a: u64, b: u64, c: u64, d: u64) -> i32
               setns(fd, nstype) -> i32   pidfd_open(pid, flags: u32) -> i32   pidfd_send_signal(pidfd, sig) -> i32
               seccomp(filter: [SockFilter]) -> i32
               getrlimit(res: i32, mut r: Rlimit) -> i32   setrlimit(res: i32, r: Rlimit) -> i32
               uname(mut u: Utsname) -> i32   chdir(@ptr path) -> i32   getcwd(mut buf) -> u64 (0: failed)
    time       clock_gettime(clk: i32, mut ts: Timespec) -> i32   nanosleep(req: Timespec, rem: u64) -> i32
               getrandom(mut buf, flags: u32) -> i64
    fds        read(fd, mut buf) -> i64   write(fd, buf) -> i64   pread(fd, mut buf, off: i64) -> i64
               pwrite(fd, buf, off: i64) -> i64   writev2(fd, a: [u8], b: [u8]) -> i64
               lseek(fd, off: i64, whence: i32) -> i64   close(fd) -> i32
               close_range(first: u32, last: u32, flags: u32) -> i32   dup(fd) -> i32   dup2(old, new) -> i32
               fcntl(fd, cmd: i32, ...arg: i32) -> i32   flock(fd, op: i32) -> i32   ftruncate(fd, len: i64) -> i32
               fsync(fd) -> i32   fchmod(fd, mode: u32) -> i32   pipe2(mut p: Pipe, flags: i32) -> i32
               poll(mut fds: [PollFd], timeout_ms: i32) -> i32
               ioctl_winsize(fd, req: u64, ...mut ws: Winsize) -> i32   ioctl_termios(fd, req, ...mut t: Termios) -> i32
               ioctl_int(fd, req, ...mut v: i32) -> i32   ioctl_arg(fd, req, ...arg: u64) -> i32
               memfd_create(@ptr name, flags: u32) -> i32
               inotify_init1(flags: i32) -> i32   inotify_add_watch(fd, @ptr path, mask: u32) -> i32
    files      openat(dirfd, @ptr path, flags: i32, mode: u32) -> i32
               statx(dirfd, @ptr path, flags: i32, mask: u32, mut stx: Statx) -> i32
               getdents64(fd, mut buf) -> i64   mkdirat(dirfd, @ptr path, mode: u32) -> i32
               unlinkat(dirfd, @ptr path, flags: i32) -> i32
               renameat(od, @ptr old, nd, @ptr new) -> i32   renameat2(od, @ptr old, nd, @ptr new, flags: u32) -> i32
               linkat(od, @ptr old, nd, @ptr new, flags: i32) -> i32   symlinkat(@ptr target, nd, @ptr link) -> i32
               readlinkat(dirfd, @ptr path, mut buf) -> i64   faccessat(dirfd, @ptr path, mode: i32, flags: i32) -> i32
               fchmodat(dirfd, @ptr path, mode: u32, flags: i32) -> i32
               open_tree(dirfd, @ptr path, flags: u32) -> i32   move_mount(from_fd, @ptr from, to_fd, @ptr to, flags: u32) -> i32
    sockets    socket(domain, ty, proto) -> i32   socketpair(domain, ty, proto, mut sv: Pipe) -> i32
               connect_in(fd, addr: SockAddrIn, len: u32) -> i32   connect_un(fd, addr: SockAddrUn, len: u32) -> i32
               bind_in(..) -> i32   bind_un(..) -> i32   listen(fd, backlog) -> i32
               accept4(fd, addr: u64, len: u64, flags: i32) -> i32          pass 0, 0 for no address
               getsockname_in(fd, mut addr: SockAddrIn, mut len: u32) -> i32
               setsockopt_int(fd, level, name, mut value: i32, len: u32) -> i32
               getsockopt_int(fd, level, name, mut value: i32, mut len: u32) -> i32
               shutdown(fd, how) -> i32   send(fd, buf, flags: i32, addr: u64, len: u32) -> i64
               sendto_in(fd, buf, flags, addr: SockAddrIn, len: u32) -> i64   recv(fd, mut buf, flags, addr: u64, len: u64) -> i64
    signals    sigprocmask(how: i32, set: SigSet, old: u64) -> i32   sigprocmask_get(how, set: u64, mut old: SigSet) -> i32
               signalfd(fd, mask: SigSet, flags: i32) -> i32
    memory     mmap(addr: u64, len: u64, prot: i32, flags: i32, fd: i32, off: i64) -> u64 (MAP_FAILED)
               munmap(addr, len) -> i32   madvise(addr, len, advice: i32) -> i32
               mem_read(addr: u64, mut dst: [u8])   mem_write(addr: u64, src: [u8])

Constants (252; `grep '^pub const' src/os.blood`): errno `EPERM ENOENT EINTR EAGAIN EEXIST ...`;
`O_RDONLY O_WRONLY O_RDWR O_CREAT O_EXCL O_TRUNC O_APPEND O_NONBLOCK O_CLOEXEC O_DIRECTORY
O_NOFOLLOW O_PATH ...`; `AT_FDCWD AT_*`; `STATX_*`; `S_IF*`; `DT_*`; `F_*`; `LOCK_*`; `POLLIN
POLLOUT POLLERR POLLHUP ...`; `SIGINT SIGTERM ... SIG_BLOCK SIG_UNBLOCK SIG_SETMASK`; `WNOHANG ...`;
termios (`TCGETS TCSETS TIOCGWINSZ ICANON ECHO ISIG VMIN VTIME ...`); sockets (`AF_INET AF_UNIX
SOCK_STREAM SOCK_DGRAM SOCK_CLOEXEC SOCK_NONBLOCK SOL_SOCKET IPPROTO_TCP TCP_NODELAY TCP_QUICKACK
MSG_* SHUT_*`); `PROT_* MAP_* MADV_*`; `IN_*`; `PR_*`; `CLONE_*`; `SECCOMP_* BPF_*`; `RLIMIT_*`;
`CLOCK_MONOTONIC CLOCK_REALTIME`. Zig's `linux.O{ .ACCMODE = .WRONLY, .CREAT = true }` is
`awl.os.O_WRONLY | awl.os.O_CREAT`.

Missing a syscall or constant? Add the op to `extern service L` (and a wrapper to `src/shim.c`
only if the libc has no function of that shape: variadic struct arguments, raw `syscall()`), add
a test to `src/os_tests.blood`, land. Struct parameters are passed by address (`mut` when the
kernel writes them); a `[u8]` passes pointer and length as two C arguments unless marked `@ptr`.

### 10.2 awl.sys

    stdin stdout stderr: i32 = 0 1 2          tick_ms: u64 = 200
    State { envp, tick, last_tick, in_tick, event_fd, event, in_event, settle, settle_at, key_fd, sigfd, on_quit, winch_fd, resized }
    check(rc: i64) -> u64 needs Os fails Err          value or error of a raw result; errno kept for last_errno()
    check32(rc: i32) -> i32 needs Os fails Err        the same for an i32 result
    last_errno() -> i32 needs Os                      Zig: sys.last_errno
    exit(code: u8) needs Os                           exit_group; no defer runs
    exit_as<T>(code: u8) -> T needs Os                exit in expression position
    panic(msg: [u8]) needs Os                         @panic: terminal back, "awl: panic: msg", exit 134
    panic_as<T>(msg: [u8]) -> T needs Os              panic in expression position
    unreachable_<T>() -> T needs Os                   Zig's unreachable where a value is expected
    term_guard(inverse: [u8]) -> bool needs Os        register what puts the terminal back on a trap or panic
    term_unguard() needs Os                           drop the registration
    show(terminal: i32, bytes: [u8]) needs Os         write to a terminal, errors ignored
    write_all(fd: i32, bytes: [u8]) needs Os fails Err   all of bytes; short writes looped, EINTR retried
    read(fd: i32, mut buf: [u8]) -> u64 needs Os fails Err   one read, EINTR retried; 0 is the end
    read_into(mut b: Buf, fd: i32, max: u64) -> u64 needs Os fails Err   `dst = b.extend(max); n = read(fd, dst); b.truncate(..)` in one call
    quick_ack(fd: i32) needs Os                       TCP_QUICKACK
    close(fd: i32) needs Os
    z(mut buf: [u8], s: [u8]) -> u64                  NUL-terminate s into buf (cut at buf.len()-1); returns the length
    zs(s: [u8]) -> Vec<u8>                            s + NUL, owned, cut at 4095 bytes (a `[4096]u8` + sys.z)
    open(path: [u8], flags: i32, mode: u32) -> i32 needs Os fails Err   openat(AT_FDCWD); path need not be NUL-terminated
    pipe(flags: i32) -> awl.os.Pipe needs Os fails Err
    now_ns() -> u64 needs Os                          CLOCK_MONOTONIC
    wall_sec() -> i64 needs Os     wall_ms() -> i64 needs Os
    sleep_ns(ns: u64) needs Os
    isatty(fd: i32) -> bool needs Os                  TIOCGWINSZ works
    term_rows() -> u16 needs Os    term_cols() -> u16 needs Os
    getenv(a: App, name: [u8]) -> Option<[u8]>        borrows all of `a` (section 4.1)
    getenv_in(envp: [Vec<u8>], name: [u8]) -> Option<[u8]>   `getenv_in(a.sys.envp, "HOME")`: borrows only the list
    set_envp(mut a: App, entries: [str])              tests: `sys.envp = &.{ "HOME=/h" }`
    os_environ() -> Vec<Vec<u8>> needs Os             the real environment (main)
    os_args() -> Vec<Vec<u8>> needs Os                argv, argv[0] included
    blank_arg(i: u64) needs Os                        overwrite argv[i] with spaces (a prompt must not show in ps)
    config_path(a: App, mut buf: [u8], sub: [u8]) -> u64    $XDG_CONFIG_HOME or ~/.config, + sub; the length
    home_config(a: App, mut buf: [u8], sub: [u8]) -> u64    ~/.config + sub
    Args { .. }  Args.new()  Args.of(list: [str])  x.add(s: [u8])  x.get(i) -> [u8]     an argv/envp for execve
    child_envp(src: [Vec<u8>], max: u64) -> Args      a child's environment: no AWL_* entries
    envp_args(src: [Vec<u8>]) -> Args                 all of src
    execve(path: [u8], argv: Args, envp: Args) -> i32 needs Os    returns only on failure (-1)
    wait_pid(pid: i32) -> i32 needs Os                the raw wait status (awl.os.WEXITSTATUS ...)
    system_tool(a: App, name: [u8], mut buf: [u8]) -> Option<u64> needs Os   a desktop helper's path
    read_file(path: [u8], mut buf: [u8]) -> u64 needs Os fails Err
    exists(path: [u8]) -> bool needs Os
    peak_rss_kb() -> u64 needs Os    rss_kb() -> u64 needs Os
    maybe_tick(mut a: App) needs Os                   run the tick hook when tick_ms have passed
    run_event(mut a: App) -> bool needs Os            run the event hook
    event_poll(a: App) -> awl.os.PollFd               the pollfd of the event fd (fd -1 when none)
    settle_due(mut a: App) needs Os    settle_ms(a: App, ms: i32) -> i32 needs Os
    key_tick(mut a: App) needs Os                     run the tick hook now
    setup_signals(mut a: App) needs Os                block SIGINT/SIGPIPE, open a.sys.sigfd
    catch_quit(mut a: App, f: awl.hooks.Quit) needs Os
    watch_resize(mut a: App, f: awl.hooks.Resized) needs Os    drain_resize(mut a: App) needs Os
    drain_signals(mut a: App) needs Os    unblock_all() needs Os

(`Os` = `{ awl.os.Os }`, `Err` = `{ awl.err.Err }`, `App` = `awl.app.App`, `Buf` = `awl.buf.Buf`.)

Paths: awl.sys functions take plain bytes and terminate them themselves. Only raw `awl.os.L`
ops need the NUL: `let p = awl.sys.zs(path); awl.os.L.unlinkat(awl.os.AT_FDCWD, p, 0)`.

Spawning a child (fork + execve), as every Zig caller does it:

    let argv = awl.sys.Args.of(["sh", "-c"]); argv.add(cmd)
    let envp = awl.sys.child_envp(a.sys.envp, 256)
    let pid = awl.os.L.fork()
    if pid == 0 {
        awl.sys.unblock_all()
        let _ = awl.sys.execve("/bin/sh", argv, envp)
        awl.os.L.exit_now(127)
    }
    let status = awl.sys.wait_pid(pid)

Build everything the child needs BEFORE the fork, as the Zig code does. A child that holds a
pipe's write end must close it before it reads the pipe to its end (a test hung 30 s on that).

### 10.3 awl.buf

    Buf { data, cap }                                 cap is `b.cap` (a field), len is `b.len()`
    Buf.init(cap: u64) -> Buf                         no allocation, no syscall; cap rounded up to 4096
    b.len() -> u64          b.items() -> [u8]         a view: finish with it before the next write to b
    b.items_mut() -> [u8]   b.set(i, c)               `b.items()[i] = c`
    b.extend(n: u64) -> u64                           grow by n zero bytes, cut at cap; returns how many
    b.tail_mut(k: u64) -> [u8]                        the last k bytes, writable (read into them)
    b.add(s: [u8])          b.byte(c: u8)             append, cut at capacity without a word
    b.print(fmt: [u8], args: [Arg])                   formatted append (below)
    b.free()                b.full() -> bool          b.reset()
    b.truncate(n: u64)                                keep the first n bytes
    b.set_len(n: u64)                                 Zig's `b.len = n`
    Arg = S([u8]) | U(u64) | I(i64) | C(u8) | F(f64)
    fmt_into(mut out: std.bytes.Bytes, fmt: [u8], args: [Arg])
    format(fmt: [u8], args: [Arg]) -> Vec<u8>                         std.fmt.allocPrint
    buf_print(mut dst: [u8], fmt, args) -> u64 fails Err              std.fmt.bufPrint: the length; .NoSpaceLeft
    buf_print_z(mut dst: [u8], fmt, args) -> u64 fails Err            std.fmt.bufPrintZ
    utf8_seq_len(c: u8) -> u64          utf8_decode(s: [u8]) -> Option<u32>
    escape(mut out: Buf, s: [u8])       JSON string escaping with UTF-8 repair
    str_(mut out: Buf, s: [u8])         `"s"` as a JSON string (Zig: buf.str)

Formats: the Zig format string is kept as it is and the tuple becomes a list of `Arg`:

    Zig:   b.print("{s}: {d} of {d}\n", .{ name, i, n });
    Blood: b.print("{s}: {d} of {d}\n", [.S(name), .U(i), .U(n)])

| Zig argument | Arg |
|---|---|
| a slice / string literal for `{s}` | `.S(x)` |
| an unsigned integer of any width (`{d}`, `{x}`, `{X}`, `{o}`, `{b}`, `{}`) | `.U(x.to_u64())` (a `u64` goes in as it is) |
| a signed integer | `.I(x.to_i64())` |
| a byte for `{c}` | `.C(x)` |
| a code point for `{u}` | `.U(cp.to_u64())` |
| a float for `{d}`, `{d:.1}`, `{d:.2}` | `.F(x)` |
| an enum for `{s}` with `@tagName(x)` / an error for `{s}` with `@errorName(e)` | `.S(tag_name(x))` (a `match` you write) / `.S(awl.err.name(e))` |
| a bool for `{}` | `.S(if x { "true" } else { "false" })` |

Supported after the colon: `[fill][<^>][width][.precision]` (`{d:0>2}`, `{d: >4}`, `{s:<12}`,
`{x:0>4}`, `{d:.1}`); `{{` and `}}`. A width pads to code points. The format is read at run
time: a placeholder count that does not match the arguments trips an assert, so every format
needs a test that runs it. Floats print as Zig's do (shortest round-trip decimal, never an
exponent, precision rounds that decimal half up: `1.005` at `.2` is `1.01`); 30 values are
pinned against Zig 0.16 output in `src/buf_tests.blood`. A Zig `f32` printed with `{d}` would
need the f32's shortest decimal; awl prints none (look.zig's f32s are never printed).

`"$x"` string interpolation is for throwaway text only: its float and enum forms differ from
Zig's. Use `print`/`format`.

### 10.4 awl.zig (std.mem, std.fmt.parseInt, std.ascii)

All take and return bytes; a `str` literal is accepted wherever a `[u8]` parameter stands.

    b(s: [u8]) -> [u8]                                a literal as a [u8] VALUE: `x ?? awl.zig.b("")`
    eql(a, b) -> bool        starts_with(h, p)        ends_with(h, s)
    index_of(h, n) -> Option<u64>      index_of_pos(h, start, n)      last_index_of(h, n)
    index_of_scalar(h, c: u8)          index_of_scalar_pos(h, start, c)   last_index_of_scalar(h, c)
    index_of_any(h, set)     index_of_any_pos(h, start, set)   index_of_none(h, set)   last_index_of_any(h, set)
    contains_byte(set, c) -> bool      count(h, n) -> u64
    trim(s, set) -> [u8]     trim_left(s, set)        trim_right(s, set)        WHITESPACE = " \t\n\r" + 0x0b 0x0c as std.ascii.whitespace
    copy(mut dst, src)                                @memcpy (equal lengths, asserted)
    copy_within(mut b, dst_at, src_at, n)             std.mem.copyForwards/Backwards inside one buffer
    put_u16_be/le(mut b, at, v)  put_u32_be/le  put_u64_be/le          std.mem.writeInt
    Span { a, b }  r.len()                            a range of a text: `s[r.a..r.b]`
    split_scalar(c) -> Split   split_seq(d)   split_any(set)
    it.next(s) -> Option<Span>   it.first(s) -> Span   it.peek(s) -> Option<Span>   it.rest_from(s) -> u64
    tokenize_scalar(c) -> Tokens   tokenize_any(set)   tokenize_seq(d)
    it.next(s) -> Option<Span>   it.peek(s) -> Option<Span>   it.rest_from(s) -> u64
    parse_uint(s, base: u8, max: u64) -> u64 fails Err      std.fmt.parseInt(uN, s, base): `_` allowed, `+`, base 0 prefixes; .Overflow, .InvalidCharacter
    parse_u64(s, base) -> u64 fails Err
    parse_int(s, base, bits: u64) -> i64 fails Err          signed, of 8/16/32/64 bits
    parse_i64(s, base) -> i64 fails Err
    is_digit is_upper is_lower is_alphabetic is_alphanumeric is_hex is_whitespace is_print is_control is_ascii (c: u8) -> bool
    to_lower(c) -> u8   to_upper(c) -> u8
    eql_ignore_case(a, b)   starts_with_ignore_case(h, p)   ends_with_ignore_case(h, s)   index_of_ignore_case(h, n)

The iterators give SPANS and take the text at every call, because a view returned by a method
of a `mut` iterator would freeze the iterator (section 14, trap 9):

    Zig:   var it = std.mem.splitScalar(u8, line, '=');        Blood: let it = awl.zig.split_scalar('=')
           const k = it.first();                                      let k = it.first(line)
           const v = it.rest();                                       let key = line[k.a..k.b]
                                                                      let v = line[it.rest_from(line)..]
    Zig:   while (it.next()) |part| { use(part); }             Blood: while it.next(s) is .Some(r) { use(s[r.a..r.b]) }

`s` must be the same text at each call. Parts may be held together and across writes to other
things (tested). A delimiter set or sequence is at most 16 bytes.

### 10.5 awl.testing, awl.err, awl.hooks

    awl.testing.tmp_dir() -> Vec<u8> needs Os            a fresh empty folder ($TMPDIR or /tmp)
    awl.testing.remove_tree(path: [u8]) needs Os         rm -rf, symlinks not followed
    awl.testing.write_file(path, data) needs Os          awl.testing.read_file(path) -> Vec<u8> needs Os
    awl.testing.join(path, name) -> Vec<u8>
    awl.err.Err { e: E }    awl.err.of(e) -> Err    awl.err.name(e) -> str    awl.err.from_errno(code: i32) -> E
    awl.hooks.tick(mut a, h: Tick)   event(mut a, h: Event) -> bool   settle(mut a, h: Settle)   quit(mut a, h: Quit)
    awl.hooks.resized(mut a, h: Resized)   ask(mut a, h: Ask) -> awl.tools.Answer   steer(mut a, h: Steer) -> Option<Vec<u8>>
    awl.hooks.session_start(mut a, h: SessionStart, how: [u8])   session_lost(mut a, h: SessionLost)
    awl.hooks.ui_hook(mut a, h: UiHook)   prompt_rows(mut a, h: PromptRows, mut b: Buf, w: u64) -> u64   wrap_out(mut a, h: WrapOut, s: [u8])
    awl.hooks.State { count, captured, steer_text }      state of the test doubles
    awl.build_options.version / commit: str   no_skills / no_todo: bool

## 11. Zig idiom -> our Blood idiom

Text. ALL text is bytes: `[u8]` for a borrowed slice, `Vec<u8>` for an owner, `[u8; N]` for a
stack buffer. `str` appears only as the type of literals and constants.

| Zig | Blood (ours) |
|---|---|
| `[]const u8` parameter | `s: [u8]` |
| `[]u8` parameter (written) | `mut s: [u8]` |
| returning a sub-slice of a parameter | `-> [u8]`, e.g. `s[i..j]` |
| owned / stored text | `Vec<u8>`: `s.to_vec()`, `b"lit".to_vec()`, `x.clone()` |
| `"lit"` as an argument | `"lit"` |
| `"lit"` as a value (`orelse ""`, an `if` arm, a `let`) | `awl.zig.b("lit")`, or `let x: [u8] = "lit"` |
| comparing with a literal | `s.eq(b"lit")` or `awl.zig.eql(s, "lit")` |
| `s.len`, `s[i]`, `s[a..b]`, `s[a..]` | `s.len()`, `s[i]`, `s[a..b]`, `s[a..]` |
| `'a'` | `'a'` (a `u8`; non-ASCII: the number) |
| `std.mem.eql(u8, a, b)` | `awl.zig.eql(a, b)` or `a.eq(b)` |
| `std.mem.startsWith / endsWith` | `awl.zig.starts_with / ends_with` |
| `std.mem.indexOf(u8, h, n)` | `awl.zig.index_of(h, n)` (`Option<u64>`) |
| `std.mem.indexOfScalar / indexOfScalarPos / lastIndexOfScalar / indexOfAny / indexOfPos / lastIndexOf / indexOfNone` | the `awl.zig.` name in snake case |
| `std.mem.trim(u8, s, " \t")` / `trimLeft` / `trimRight` | `awl.zig.trim(s, " \t")` / `trim_left` / `trim_right` |
| `std.mem.splitScalar / splitSequence / splitAny / tokenizeScalar / tokenizeAny` | section 10.4 |
| `std.mem.sliceTo(p, 0)`, `std.mem.span(p)` | `awl.os.cstr(buf)` |
| `std.mem.count` | `awl.zig.count` |
| `@memcpy(dst[0..n], src)` | `awl.zig.copy(mut dst[0..n], src)` |
| `@memset(b, 0)` | `std.slice.fill(mut b, 0)` |
| `std.mem.copyForwards(u8, b[0..], b[k..n])` | `awl.zig.copy_within(mut b, 0, k, n - k)` |
| `std.mem.readInt(u32, p, .big)` | shifts: `(p[0].to_u32() << 24) \| ...` |
| `std.mem.writeInt(u32, p, v, .big)` | `awl.zig.put_u32_be(mut b, at, v)` |
| `std.fmt.parseInt(u32, s, 10) catch return null` | `awl.zig.parse_uint(s, 10, std.u32.MAX.to_u64()) ?? return .None` then `.to_u32()` |
| `std.fmt.parseInt(usize / u64, s, 10)` | `awl.zig.parse_u64(s, 10)?` |
| `std.fmt.parseInt(i32, s, 10)` | `awl.zig.parse_int(s, 10, 32)?.to_i32()` |
| `std.ascii.isDigit / isAlphabetic / toLower / eqlIgnoreCase` | `awl.zig.is_digit / is_alphabetic / to_lower / eql_ignore_case` |
| `b.print(fmt, .{..})` | `b.print(fmt, [..])` (section 10.3) |
| `std.fmt.bufPrint(&buf, fmt, .{..}) catch return` | `let n = awl.buf.buf_print(mut buf, fmt, [..]) ?? return` then `buf[0..n]` |
| `std.fmt.bufPrintZ` | `awl.buf.buf_print_z` (the NUL is at `buf[n]`) |
| `std.fmt.allocPrint` | `awl.buf.format(fmt, [..])` |
| `var buf: [4096]u8 = undefined;` | `let buf: [u8; 4096] = [0; 4096]` |
| a sentinel string `[:0]const u8`, `sys.z(&zb, path)` | `let p = awl.sys.zs(path)` (owned), or `let n = awl.sys.z(mut zb, path)`; pass `p` / `zb` to `@ptr` params |
| `a ++ b` at comptime | one literal, or `pub const X: str = "${A}${B}"` |
| a multi-line `\\` string | `r#"..."#` raw string (main.blood's usage text was generated; see `/tmp/claude-0/s/888852506525/scratchpad/tools/gen_main_text.py`) |
| `@embedFile("x")` | a generated `.blood` file of constants (ask the build owner; `scripts/build-blood.sh` generates `buildinfo.blood` the same way) |

Types and values.

| Zig | Blood (ours) |
|---|---|
| `usize`, `u21`, `u3` and other odd widths | `u64`, `u32`, `u8` (mask where the width mattered) |
| `@intCast(x)`, `@truncate(x)`, `@as(T, x)`, `@bitCast` between ints | `x.to_u8()` ... `x.to_i64()`: keep the low bits, never trap (`0x1ff.to_u8() == 255`, `(-1i32).to_u32() == 4294967295`) |
| `@intFromBool(b)` | `if b { 1 } else { 0 }` |
| `@intFromEnum(e)` / `@enumFromInt(n)` / `@tagName(e)` | hand-written `code(e)` / `from_code(n)` / `tag_name(e)` next to the enum |
| `@floatFromInt(n)` / `@intFromFloat(f)` | `n.to_f64()` / `f.to_u64()` |
| `a +% b`, `a -% b`, `a *% b` | `a.wrapping_add(b)`, `.wrapping_sub`, `.wrapping_mul` |
| `a +\| b`, `a -\| b` | `a.saturating_add(b)`, `a.saturating_sub(b)` |
| `@min(a, b)`, `@max(a, b)` | `std.num.min(a, b)`, `std.num.max(a, b)` (same type on both sides) |
| mixed-width arithmetic | convert first: `n + k.to_u64()` |
| `?T`, `null` | `Option<T>`, `.None`, `.Some(x)` |
| `struct { a: u32 = 0 }`, `.{ .a = 1 }` | `pub struct S { pub a: u32 = 0 }`, `S { a: 1 }` |
| `enum { yes, no }` | `@derive(Copy, Eq) pub enum Answer { yes, no }` (Zig's tag spelling kept) |
| `union(enum)` | `enum` with payloads |
| `packed struct(u8) { bold: bool, dim: bool }`, bit flags | a `u8` and constants: `pub const F_BOLD: u8 = 1`; test `f & F_DIM != 0`; clear `f & ~F_DIM` |
| a tuple return `struct { a: T, b: U }` | a named struct, or a tuple `(T, U)` with `let (x, y) = f()` |
| `[_]T{ .. }` const table | `pub const T: [Row; N] = [Row { .. }, ..]` |
| `std.ArrayList(T)` (rare in awl) | `Vec<T>` |

Control flow.

| Zig | Blood (ours) |
|---|---|
| `switch (c) { 0, 9, 10 => a, '0'...'9' => b, else => d }` | `match c { 0 \| 9 \| 10 => a, x if x >= '0' && x <= '9' => b, _ => d }` |
| `switch (e) { .a => .., .b => .. }` | `match e { .a => .., .b => .. }` (exhaustive, or `_ =>`) |
| `while (i < n) : (i += 1) { if (skip) continue; .. }` | `for i in 0..n { if skip { continue } .. }` when `i` is not changed in the body; else `while i < n { if skip { i += 1; continue } .. i += 1 }` (the increment before EVERY `continue`) |
| `for (xs) \|x\|`, `for (xs, 0..) \|x, i\|` | `for x in xs { }`, `for i in 0..xs.len() { let x = xs[i] .. }` |
| `inline for (table) \|row\|` | `for row in TABLE { }` over a const array |
| `outer: while .. { .. break :outer; }`, `continue :outer` | a helper `fn` that `return`s (nested search), or a `done` flag |
| `const v = blk: { .. break :blk x; };` | an `if`/`else`/`match` expression, or a small helper fn |
| `defer`, `errdefer` | `defer`, `errdefer` |
| `if (cond) a else b` | `if cond { a } else { b }` |
| `comptime` checks, `std.debug.assert` | `assert cond` |
| `@panic("m")`, `unreachable`, `sys.exit(n)` | section 8 |
| `var x = a; x = b;` | `let x = a` then `x = b` (every `let` is assignable) |
| `_ = f();` | `let _ = f()` |
| `fn f(self: *S)`, `fn f(self: *const S)` | `pub fn S.f(mut s: S)`, `pub fn S.f(s: S)` |
| `fn f(out: *Buf)` | `mut out: awl.buf.Buf`, called `f(mut out)` / `f(mut a.ui.out)` |
| `fn f(x: *u32)` (an out parameter) | `mut x: u32`, called `f(mut x)` with `x` a local (a literal such as `mut [0u8; 4]` is refused) |

Tests.

| Zig | Blood |
|---|---|
| `test "name" { .. }` | `test "name" { .. }` in `src/foo_tests.blood`, `namespace awl.foo` |
| `try std.testing.expect(c)` | `assert c` |
| `try std.testing.expectEqual(a, b)` | `assert b == a` |
| `try std.testing.expectEqualStrings(a, b)` | `assert b.eq(a)` (print both with `dbg(..)` and `--show-output` when hunting) |
| `try std.testing.expectError(error.X, f())` | `let r = try f()` then `assert r == .Err(awl.err.Err { e: .X })` (or `r.is_err()`) |
| `sys.envp = &.{ "HOME=/h" };` | `awl.sys.set_envp(mut a, ["HOME=/h"])` |
| a hook set to an inline test fn | a test-double tag (`.Count`, `.Fixed(..)`, `.Capture`); add one to awl.hooks if none fits |
| `std.testing.tmpDir` | `awl.testing.tmp_dir()` + `defer awl.testing.remove_tree(dir)` |

## 12. Tests: writing and running

- Port EVERY `test` block of the Zig file, in order, same names. A test title must be unique
  in its namespace and must not equal a function name of it (`test "trim"` next to `fn trim`
  is `duplicate_definition awl.zig.trim`): rename the test (`"trim: sets"`).
- A test that needs the OS wraps its body in `provide { awl.os.Os } { .. }`. A test that needs
  state makes `let a = awl.app.App.new()`. Pure tests need neither.
- Tests fork freely (the sys and os tests do); a forked child must leave with
  `awl.os.L.exit_now`, never by returning.
- A test has 30 s by default (`--timeout SEC`).

      blood check                         # the WHOLE tree: types, ownership. Always. 0.4 s
      blood test                          # every test (0.3 s warm; cached verdicts)
      blood test src/foo.blood            # one module's tests
      blood test -k "words of the title"  # by title (repeatable)
      blood test -k "title" --show-output # with dbg() output
      scripts/blood-test.sh [same args]   # check + test in one, generates buildinfo if missing
      scripts/build-blood.sh              # before calling anything done: the release build compiles more

  `blood test` checks only what the chosen tests reach and prints `refused=N` for tests whose
  code does not compile; a run with `refused` other than 0 is a failure. `blood check` is the
  only thing that looks at everything.
- `dbg(x)` prints file:line and the value; remove before landing.

## 13. Building

    scripts/build-blood.sh            # static musl release binary -> blood-out/awl (BLOOD_CPU=generic)
    scripts/build-blood.sh --dev      # fast host-libc build -> blood-out/awl-dev (1.3 s)
    scripts/build-blood.sh --gen      # only src/buildinfo.blood
    options: --commit SHA  --no-skills  --no-todo  -o FILE  --target TRIPLE;  env BLOOD_DB, BLOOD_CPU

`src/buildinfo.blood` is generated (version from build.zig.zon, commit by build.zig's
`gitCommit` rule: "unknown" outside a checkout's top level); it is gitignored, and a box takes
the home tree's commit. `awl.build_options.no_skills` / `no_todo` are constants, so
`if (build_options.no_todo)` ports as a plain `if`. aarch64 (`--target
aarch64-unknown-linux-musl` with `BLOOD_MUSL_SYSROOT`) was not built here: no sysroot on this
machine.

## 14. Compiler traps met while building the foundation

| # | What was written | Diagnostic | Fix |
|---|---|---|---|
| 1 | `c[0..7].to_owned()` on a `str` | `no method .to_owned on str` | `.clone()` |
| 2 | a failing call as the last expression, no `?` | `unhandled_failure` | `g(x)?` |
| 3 | `x ?? ""`, `if c { "a" } else { v }` with `[u8]` on the other side | `expected [u8], found str` | `awl.zig.b("")`, or a typed `let` |
| 4 | `b""[..]` | `this [] has no element type` | `awl.zig.b("")` |
| 5 | `"lit".bytes()`, `.as_bytes()` | no such method | a `str` literal already passes as `[u8]` argument |
| 6 | `f(mut [0u8; 4])` | refused: a literal is not a place | a local, then `f(mut tmp)` |
| 7 | `set_envp(mut a, ["HOME=/h", c[0]])` with `c` an item of a `[[str; 2]; 5]` loop | `mut_place_empty` reported at a LATER `mut` argument | `c[0].clone()` |
| 8 | `test "trim"` beside `fn trim` | `duplicate_definition awl.zig.trim` | another title |
| 9 | an iterator method `next(mut it) -> Option<[u8]>` called twice while the first part is in use; also with `from { s }`, with the text passed per call, and `it.rest()` after a loop that kept a part | `live_view`, or `[lower] unsupported ownership: BIR ownership rule LenderKilled: lender was overwritten or dropped while a loan was live` | return indices (`awl.zig.Span`), slice the text at the call site |
| 10 | `match try f() { .Ok(v) => .. }` | `syntax_error: expected a newline or ';'` | `let r = try f()` then `match r` |
| 11 | `f: (mut App, u64) -> () fails awl.err.Err` as a closure parameter type | `syntax_error: a closure type forwards \`fails E\`` | generic `fails E` on the type and the function |
| 12 | `r == .Err(..)` where the Ok type is `()` | `trait_impl: no impl of the required trait for \`()\`` | `r.is_err()` |
| 13 | `let _ = v.pop()`, `v.insert(0, x)` | `unhandled_failure: std.Vec.pop raises std.NotFound` | `v.truncate(v.len() - 1)`; build the list in order; or `?? ..` |
| 14 | `pt.to_i64()` where `pt` is already `i64` | `dot_call: no method .to_i64 on i64` | drop the conversion |
| 15 | a view into `a` held across `f(mut a)` | `live_view` / `aliased_loop_source` / `call_aliases` | section 4.1 |
| 16 | `println(..)` | `unbound_name: println` | `dbg(..)` in tests; `awl.sys.show(2, ..)` in code |
| 17 | glibc `getppid()` under a seccomp filter that returns an errno | returns raw -1 with errno unset | test with a syscall that goes through errno (`socket`) |
| 18 | a child that inherited a pipe's write end reads the pipe to EOF | the test hangs until the 30 s timeout | close the write end in the child first |
| 19 | `ld_flags: ["-Wl,--no-eh-frame-hdr"]` in package.blood | `'-Wl,--no-eh-frame-hdr' is not allowed in 'ld_flags'` | none found |
| 20 | `"$f"` for a float | `7.0`, `1e-7`, `NaN`: not what Zig prints | `awl.buf.format("{d}", [.F(f)])` |
| 21 | `if h.o is .Some(p) { p.x = 5 }` | NO diagnostic; the write is lost (verified: the field still reads 1) | rebuild the payload: `h.o = .Some(P { x: 5, ..p })`, or keep a plain field beside a `bool` |
| 22 | `assert f() ?? 1 == 1` | `untyped_literal: the literal has no type from its slot` | parenthesise and suffix: `(f() ?? 1u64) == 1` |

blood-lang.md section 17 lists 30 more (casts, `enum X { A = 1 }`, no labelled break, no nested
`fn`, no `const` inside a fn, `'é'`, ...).

## 15. Where the foundation departs from the first plan

- awl.os ops return RAW results and errno is read with `awl.os.e(rc)`; they do not `fail` with
  `std.os.Errno`. Reason: the Zig code is written against `linux.errno(linux.x(..))`, branches
  on EINTR/EAGAIN/EEXIST inline in dozens of places and runs syscalls in forked children; the
  raw form ports those line for line. Fallible wrappers live in awl.sys (`check`, `check32`).
- CPU differences are handled in `src/shim.c` at compile time (libc headers), not with a
  run-time CPU switch in Blood. Constants in awl.os are the x86_64 numbers.
- `Buf`'s capacity is rounded to 4096 on every CPU (Zig: 65536 on aarch64).
- `awl.zig` and `awl.testing` are extra namespaces with no Zig file behind them.
- `awl.hooks.State` exists (counters for the test doubles).

## 16. Porting one module: checklist

1. `BOX=$(scripts/portbox.sh <label>)`; read `/home/user/awl/src/foo.zig` top to bottom.
2. List its file-level `var`s -> `State` fields; its stored function pointers -> hook tags.
3. Write `src/foo.blood` over the stub: header comment (what changed from Zig and why), `State`,
   `new_state`, then every function in the Zig order, same names in snake case.
4. Decide per function: pure (no `a`, no `needs`), reads state (`a`), writes state (`mut a`),
   reaches the OS (`needs { awl.os.Os }`), can fail (`fails { awl.err.Err }`).
5. Port the tests into `src/foo_tests.blood`. Add tests for every format string.
6. `blood check`, `blood test src/foo.blood`, then the whole `blood test`.
7. Land shared-file edits first (hooks, err, os, zig, other stubs), then your module.
8. Report: what compiles, which tests pass, with the commands; every deviation; every stub you
   left or added in other modules.
