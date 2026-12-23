# awl-sandbox-tests porting specification

Scope: `src/sandbox.zig` (4348 lines, 17 tests), `src/docker.zig` (1207 lines, 5 tests), and the whole
test/build/release harness. Both source files were read completely. Line numbers are those of
`/home/user/awl/src/*.zig` at the checked-out commit (reference binary `awl 0.6.0 (864e9b7)`).

Status of the Blood statements in this file: **I compiled no Blood for this task** (the task did not ask
for it). Everything about Blood here is either quoted from `skills/blood/SKILL.md`, observed with `file`,
`ldd`, `readelf`, `strace` on binaries other agents had already built in the scratchpad, or marked
**UNVERIFIED**. Sibling documents with compiled probes: `awl-core.md`, `awl-net.md` (section 12),
`blood-sys-binding.blood` in the same folder, and the probe projects under
`/tmp/claude-0/s/888852506525/scratchpad/probes/sys/` (p3: fork/exec/poll/statx/getdents64 through an
`extern service`; p6: a seccomp filter through a C shim).

Contents

0. Facts that shape both modules
1. sandbox.zig
2. docker.zig
3. The test harness, suite by suite
4. Files that name Zig, "awl" or `src/*.zig`
5. Porting sequence, cross-module interfaces, hardest 10
6. Blockers and open questions

---

## 0. Facts that shape both modules

### 0.1 What the two files are

`sandbox.zig` is three things in one file:

1. **Path policy, in-process** (pure string and `statx`/`readlink` logic): which paths the model may
   read (`hidden`), write (`writable`), must ask for (`guardedPath`), and the lists behind them
   (`mounts`, `secrets_at`, `locks`, `hide`, `wsl`). Used by `tools.zig`, `mcp.zig`, `undo.zig`, `agy.zig`,
   `quota.zig`, `tui.zig` on every read/write/edit. This part is portable to any language.
2. **A bubblewrap command-line builder** (`options`, 1909-1998, plus about 25 helpers): turns the same
   lists into about 100 to 2000 `argv` strings for `/usr/bin/bwrap`. Order of the arguments is the
   semantics (bwrap applies mounts in order). Pure string building plus `statx`/`getdents64`/
   `/proc/net/unix` reads.
3. **Process and namespace plumbing**: start bwrap as a "holder", read its `--info-fd` JSON, `pidfd_open`
   the sandbox's first process, `setns(pidfd, CLONE_NEWUSER|NEWNS|NEWNET|NEWPID)` in a forked child for each
   command, a seccomp-BPF filter, a forked inotify watcher process that kills the sandbox, `open_tree`/
   `move_mount`, shared anonymous memory between awl and the watcher.

`docker.zig` is the same idea with Docker: `translate()` converts bwrap's argv into `docker run --mount`
options; awl copies its own executable into a state folder, mounts it at `/.awl/awl` in the container and
runs **itself** there as `awl sandbox-hold` (entrypoint) and `awl sandbox-exec FLAGS -- argv...` (per
command).

### 0.2 State model

Every piece of state is a file-level `var` (about 75 in sandbox.zig, 14 in docker.zig) or a function-local
`const S = struct { var ... }` static. Blood refuses mutable top-level values (VERIFIED by the awl-net
agent: ``rejected syntax_error: a top-level value is a `const` ``), so the port needs one
`Sandbox` state struct (and one `Docker`), owned by the program and passed `mut`.

Three behaviours depend on the globals being ordinary process memory and **must survive the move**:

- **Fork gives the child a private copy.** `execOnce` (3410) runs in a forked child and overwrites
  `holder`, `pidfd`, `net`, `ro_root`, ... to build a one-command sandbox; the parent's values are
  untouched. With a state struct this works the same as long as the child mutates its own copy.
- **Save/replace/restore.** `gitReady` (3446) and `gitStop` (3467) set the session's globals aside, call
  `ready()`/`stop()` (which act on "the sandbox the globals describe"), and put them back. In Blood:
  split the per-sandbox fields into a `Running` sub-struct (`holder, holder_out, holder_in, pidfd, net,
  ro_root, gen, hide_sum, watch_pid, cname, table`) and pass the one to act on, or `std.mem.replace` it.
- **Memory shared with a forked process.** `Shared` (2900) is `mmap(MAP_SHARED|MAP_ANONYMOUS)`; awl and
  its watcher child both read and write it with atomics (`fg: bool`, `blind_n: usize`) and plain stores
  (`n`, `at[4000]`, `blind[48]`). This cannot be a normal Blood value. Options: an FFI `mmap` and
  byte-level peek/poke through `@ptr` slices (UNVERIFIED), or replace it with a pipe/eventfd protocol
  (watcher writes "lost path" and "blind reason" records; parent writes the fg flag). The pipe design is
  simpler to make correct in Blood and is observably the same.

### 0.3 Fixed buffers whose size is observable

Zig code never allocates (two `page_allocator.dupe` calls and two `Buf`s excepted). In Blood use `str`/
`Vec`, but **keep these limits**, because exceeding them changes behaviour the suites or docs describe:

| Limit | Where | Effect when exceeded |
|---|---|---|
| 32 hidden paths, 8192 bytes of paths | `hide_max`, `HideMem.b` | `findHidden` fails: `"<entry> does not fit (at most 32 paths, 8 KB in all); awl does not start with part of the list"` (unit test checks `"f32 does not fit"`) |
| 24 locks, 16384 bytes | `locks`, `locks_b` | `cannot(p, "does not fit awl's list")` |
| 128 mounts, 131072 bytes | `mounts`, `mounts_b` | the mount is silently not added (stays hidden) |
| 2040 argv entries (`v.len - 8`), 131072 bytes of strings | `Args`, `ZStrings` | `a.overflow` -> `"the sandbox did not start: too many paths to hide or pin (sockets, linked worktrees?); AWL_SANDBOX_SOCKETS names ones to keep, or clean /tmp"` |
| 512 terminal socket ids | `term_ids` | `a.overflow` (same message) |
| 1280-byte socket path in `scanSockets` | `pb` | `a.overflow` (a refusal, never a socket left reachable) |
| 16 WSL masks, 1024 bytes | `wsl`, `wsl_b` | mask dropped |
| 4096 recorded op hashes | `ops_h` | `ops_full = true`: a folder that was there keeps what it holds |
| 262144-byte op file | `op_text` | file counts as `"(not a file, unreadable or too long)"` |
| 16384-byte config file | `plain()`, `isSubmodule`, `pinWorktrees` | `plain` -> false (not mounted); `pinWorktrees`: `c.len == conf.len` -> `own_config = true` |
| 16384 bytes of `git config` output | `gitIdentity` | the last (cut) entry is dropped (`it.peek() == null`) |
| 10000 entries / depth 32 | `walkHidden` | `"<h> has more than 10000 entries, or folders 32 deep. No command runs until the user hides less"` |
| depth 100 | `namedIn` | returns true (treated as "has a second name") |
| 40 link hops, 4096-byte path | `walkSettings` | `{kind 0, open false}` / `unsure(.., "is too long")` |
| 256 path segments | `normalize` | extra segments dropped |
| 1024 mounts | `docker.Mounts` | `overflow` -> same "too many paths" message |
| 300 bytes each for tracked / untracked names | `gitKnows` `tb`, `ub` | the list ends `", ..."` (last 4 bytes replaced + 5 written) |
| 2048 / 1024 / 1000 bytes | `HideMem.problem / followed / git` | text silently cut |
| 300 bytes of bwrap's stderr | `probe`, `build` (`msg[0..@min(len,300)]`) | cut |
| 400 bytes of docker's output | `dockerStart` | cut |
| 9000 bytes | `lock_why_b` | `wayOut` failing -> the fixed two-line "too long" message |
| 256 seen hashes (ring) | `maskListed.seen` | a path may be handled twice (harmless: `a.has`) |

The comments about "4 MB of address space" (`HideMem` mapped lazily, `noinline` on `hideEntry`,
`hideProblems`, `linksFollowed`, `hideStart`, `hideNotes`, `dockerSetup`, `dockerPrepare`, `ownConfig`,
`wslDrives`, `walkSettings`, `walkLinks`, `lockSettings`; `git_fd` 0 not -1 "to keep Args in .bss") exist
only to pass `tests/check.sh`'s panic-under-`ulimit -v` check. They have no meaning in Blood; do not
port them. (Whether that check can pass at all in Blood is section 3.2.)

### 0.4 Hashes

`std.hash.Wyhash` (seed 0; streaming `init/update/final` and one-shot `hash(seed, bytes)`) is used 11
times, always for in-memory change detection within one process (and its forks): `lockSum`, `hideSum`,
`linkSig`, `opHash`, `firstKids`, `boundSum`, `tableSum`, `termIn` ids, `maskListed.seen`. Nothing is
persisted or compared across processes that did not fork from each other, so **any 64-bit hash works**
(awl-core.md notes a wyhash in Blood's `std/hash_fast.blood`). Two details to keep: `linkSig` returns
`final() | 1` when any link was met and `0` for none (0 is the "no link" sentinel); `tableSum` adds
per-line hashes with wrapping `+%=` (order-independent sum; Blood traps on overflow, so use
`@overflow(wrap)` or xor).

### 0.5 Cycles

- `sandbox <-> docker` (essential both ways as written): sandbox calls `docker.setup/prepare/translate/
  runArgv/start/initPidfd/remove/newName/execClient`, reads `docker.cli`, `docker.config.image`,
  `docker.config.tmp_mb`, `docker.image_arch`, type `docker.Mounts`. docker calls `sandbox.writable(cli)`
  (prepare), `sandbox.restrict()` (holdMain, execMain), uses type `sandbox.Args` (runArgv, execClient),
  and in tests `sandbox.enforce`. **To break it:** move `Args` + `ZStrings` + the seccomp filter +
  `restrict()` into a leaf module (`sbx_argv`, `seccomp`); pass `writable(cli)` to `prepare` as a bool.
  Then docker imports only leaves and sandbox imports docker.
- `sandbox -> session` (`dirPath`, `mkdirs`, `view_path`) and `session -> sandbox`? (session.zig is another
  cluster's; sandbox only needs those three: a path, an mkdir -p, and a global string. Pass them in.)
- `sandbox -> sys` one way. `sandbox -> buf` one way (`Buf.init/add/print/items/free/.len`).
- Everything else imports sandbox (section 5.2); sandbox imports none of them.

### 0.6 What Blood offers for this (from SKILL.md; not compiled here)

- `std.path.join/parent/normalize/relative` exist, but **do not substitute them** for `normalize`, `under`,
  `absolute`, `dirname`: the exact edge cases below are security rules. Port the 40 lines.
- `std.sys.Fs` (read, list, exists, make_dir_all) follows symlinks and has no `O_NOFOLLOW`, `O_PATH`,
  `statx(AT_SYMLINK_NOFOLLOW)`, `getdents64` with `d_type`/`d_ino`: unusable for this file. Everything goes
  through the FFI binding (`extern service L { fn ... = "symbol"; }`, see `blood-sys-binding.blood`).
- `pkg/pty`, `pkg/watch`, `pkg/git`, `pkg/walk` exist. `pkg/watch` is UNVERIFIED for the watcher's needs
  (inotify on directories with `IN_DONT_FOLLOW|IN_ONLYDIR|IN_MASK_ADD`, in a forked child, polled together
  with a `/proc/PID/mountinfo` fd for `POLLPRI`); assume raw `inotify_*` FFI.
- `std.json` is not needed in either file (the only JSON is a substring search for `"child-pid":`).
- Blood binaries link libc (observed: the scratchpad's `spike/spike-bin` is
  `ELF 64-bit LSB pie executable, dynamically linked, interpreter /lib64/ld-linux-x86-64.so.2`, needs
  `libc.so.6`, has `PT_GNU_EH_FRAME`; `probes/blood-lang/p1musl` is `statically linked`, built by another
  agent, how: see that agent's notes). `strace` of the spike shows no `clone`: **a plain Blood program is
  single-threaded at start**, so `fork()` without `exec` (which this file does 8 ways) is not ruled out;
  it also installs 6 `rt_sigaction` handlers and a `sigaltstack`, which forked children inherit.

---

## 1. sandbox.zig

### 1.1 Purpose

The sandbox for the commands the model runs (bash tool and background jobs), and the same rules applied
in-process to read/write/edit. One bubblewrap sandbox per session ("the holder", `/bin/sh -c 'echo ready;
exec /usr/bin/sleep infinity'` inside bwrap); every command joins its namespaces with `setns`, so
commands share localhost and a PID namespace but see nothing of the host's. Inside: the filesystem
read-only except the project (git root or cwd), `/tmp`, caches and `AWL_SANDBOX_WRITE`; the home folder an
empty tmpfs but for an allowlist; secrets, sockets, session files and awl's own settings masked; guarded
files (git config/hooks, AGENTS.md, mise configs) read-only; no network unless asked; no nested user
namespaces; a seccomp filter denying keyring, io_uring and AF_VSOCK. The user's own `!cmd` is never
sandboxed. Without `/usr/bin/bwrap` the model's commands are refused (never run unsandboxed).

### 1.2 Imports and the symbols used

- `std.os.linux` (raw syscalls; list in 1.8).
- `sys.zig`: `z(buf, s) [:0]u8` (NUL-terminated copy into buf), `getenv(name) ?[]const u8`, `envp`
  (`[]const [*:0]const u8`, assignable: tests replace it), `exists(path) bool`, `open(path, flags, mode)
  !i32`, `close(fd)`, `read(fd, buf) !usize`, `readFile(path, buf) ![]u8` (reads at most `buf.len`;
  callers treat `len == buf.len` as "too long"), `writeAll(fd, bytes) !void`, `check(rc) !usize`,
  `stderr` (fd const), `configPath(buf, sub) []const u8` (`$XDG_CONFIG_HOME/<sub>` else `~/.config/<sub>`),
  `homeConfig(buf, sub)` (`~/.config/<sub>` whatever XDG says), `childEnvp(sys.envp, &buf)` (the
  environment for programs awl itself runs: git), `unblockAll()`, `drainSignals()`, `on_quit` (nullable
  hook, set to null in children), `nowNs() u64`.
- `session.zig`: `dirPath(buf) ?[]const u8` (the sessions folder, `$XDG_STATE_HOME/awl/sessions`),
  `mkdirs(path)` (mkdir -p), `view_path` (global: this run's session view file, `""` when none).
- `docker.zig`: see 0.5.
- `buf.zig`: `Buf` (growable buffer with a cap) for `table_was` (16 MiB cap), `guards` (1 MiB cap) and a
  temporary in `lost()`.
- `builtin`: `is_test` (in `ignored`: no stderr output in tests), `cpu.arch` (seccomp table).

### 1.3 File-level state

Mode flags (set by `setup`):

| Name | Type, initial | Role |
|---|---|---|
| `bwrap` | const `"/usr/bin/bwrap"` | fixed path, never PATH |
| `pub on` | bool false | commands run in the sandbox (`enforce` and the backend's program exists) |
| `pub missing` | bool false | wanted but no bwrap / docker CLI: commands refused |
| `pub backend` | `enum{bwrap, docker}` | `AWL_SANDBOX=docker` -> docker |
| `pub enforce` | bool false | path rules apply (everything but `AWL_SANDBOX=off`) |
| `pub chosen` | bool false | `AWL_SANDBOX` is set and non-empty |
| `pub net` | bool false | `AWL_SANDBOX_NET=on` and not `no_net`; also toggled by tools.zig (`/network`) |
| `ro_root` | bool false | a one-command sandbox with the project read-only (execOnce, gitReady) |
| `extra_rw` | str "" | /undo's shadow repository, writable in the git sandbox; also the "this is the git sandbox" flag |
| `pub no_net` | bool false | `AWL_NETWORK=off` |
| `pub paths_only` | bool false | `awl quota`: only path rules, no docker setup |

Paths: `pub root` (+`root_b[4096]`), `home` (+`home_b`; `$HOME` resolved, or "" if not absolute or not a
directory), `closed` (bool: home is an allowlist), `sessions` (+`sessions_b[400]`), `keep_sockets`
(`AWL_SANDBOX_SOCKETS`, a view into the environment), `gitdir` (+`gitdir_b`).

AWL_SANDBOX_HIDE: `hide: [][]const u8` / `hide_n` / `hide_b` / `hide_mem: *HideMem` (mapped on first
entry), `hide_sum: u64`, `hide_ids: [][2]u64` (dev, ino per entry), `hide_links: []u64` (linkSig per
entry at start), `hide_git: []const u8` (warning text).

Secrets and locks: const `secrets` (17 home-relative names, listed in 1.9), `secrets_at:
[secrets.len + 2][]const u8` (resolved; the last two are AWL_MCP's file and awl's own `mcp.json`),
`extra_secret_b: [2][4096]u8`; `locks: [24][]const u8`, `n_locks`, `locks_b[16384]`, `locks_used`,
`lock_sum`, `lock_why` (+`lock_why_b[9000]`), `lock_of`, `lock_var`, `lock_new`, `loose: [2]bool`,
`lock_route: usize = 2`; const strings `not_there`, `two_names`, `two_mounts` (compared by content in
`wayOut`).

Mount lists: consts `caches`, `host_caches`, `tools`, `configs`, `vars` (1.9); `Mount{at, real, rw,
named}`, `mounts: [128]Mount`, `n_mounts`, `mounts_b[131072]`, `mounts_used`.

Guarded paths: `pub const guarded` (19 entries, 1.9), `in_config: [2]bool`, `absent`, `had`, `away`,
`pub changed` (all `[guarded.len]bool`), `quiet = true`, `stale = false`, `links: [guarded.len][]const u8`
(+`links_b[2048]`; later values are heap dupes).

WSL: `wsl: [16][]const u8`, `wsl_n`, `wsl_b[1024]`.

Git operations: `ops_h: [4096]u64`, `ops_n`, `ops_full`, `op_text[262144]`; consts `plain_steps`,
`own_strategies`.

Session sandbox: `holder: pid_t = 0`, `holder_in = -1`, `holder_out = -1`, `cname: Name` (48-byte
container name), `pidfd = -1`, const `all_ns`, `unstarted`, `init_pid: u32`, `kids: u64`, `table = -1`
(fd of `/proc/PID/mountinfo`), `table_sum`, `table_was: Buf`, `guards: Buf`, `pub ended:
enum{no, restarted, replaced, terminal}`, `shared: ?*Shared`, `gen: u32` (wrapping counter).

Watcher: `watch_pid`, `watch_fired: u8`, `watch_noted`, `no_watch`, `blind_said`.

Terminals: `pinning` (mode flag for `maskSocket`), const `term_n = 8`, `term_cover: [8]bool`,
`term_ids: [512]u64`, `term_ids_n`, `term_blind`.

Git sandbox: `git_holder`, `git_out`, `git_in`, `git_name`, `git_pidfd`, `git_gen`, `git_sum`,
`own_holder = -1`.

Function statics: `unusable.S.b[600]`, `probe.S.err[400]`, `build.S.a: Args` (about 150 KB) and
`S.err[512]`, `dockerStart.S.mem: ?*Mem` (mapped), `settle.S.again: u8`, `root_z.S.b[4097]`,
`linuxPath.S.b[8192]`. These are returned-slice storage: in Blood return owned `str`.

Environment tables: `env_exact` (50 names), `env_prefix`, `env_deny` (1.9).

Seccomp: `SockFilter extern struct{code: u16, jt: u8, jf: u8, k: u32}`, `key_filter` (comptime, 1.10).

### 1.4 Public API (signature, contract)

Setup and description

- `pub fn setup(project_root: []const u8) void` (1257) : read every `AWL_SANDBOX*` setting, fill all
  lists. Order matters and is in 1.6. May `exit_group(2)` (bad AWL_SANDBOX_HIDE entry, bad docker
  setting).
- `pub fn describe(buf: []u8) []const u8` (1731) : one line for the welcome screen and system prompt
  (format in 1.11).
- `pub fn unusable() ?[]const u8` (1746) : `awl -p` with AWL_SANDBOX unset: why bwrap cannot run here, or
  null. Runs `probe()`.
- `pub fn missingWhy() []const u8` (1843).
- `pub fn showConfig(d: []const u8) void` (105) : make awl's own config folder when a mount or an open home
  shows it, so it can be hidden whole.
- `pub fn showSkill(dir: []const u8) void` (1093) : `mount(dir, .ro)`.
- `pub fn hideSecret(i: u1, p: []const u8) void` (523) : `secrets_at[secrets.len + i] = resolve(p)`.
- `pub fn scratch(buf: []u8, name: []const u8) ?[:0]const u8` (1336) :
  `"<sessions or /tmp>/.awl-<pid>-<name>"`.

Settings locks

- `pub noinline fn lockSettings() ?[]const u8` (117) : walk every path to a settings file; lock what
  commands could write; null, or a three-line explanation.
- `pub fn trustOpen() bool` (129) : `enforce and (loose[0] or lock_why.len > 0)`.
- `pub fn unlockable() ?[]const u8` (236) : `lock_why` or null.
- `pub fn namesLock(line: []const u8) bool` (323) : `line` contains the project-relative name of a lock.
- `pub fn lockedHere(p: []const u8) bool` (492).
- `pub fn plainFile(p: []const u8) bool` (500) : resolved `p` is a regular file or absent, and not under
  `/proc` or `/sys`.

AWL_SANDBOX_HIDE

- `pub fn findHidden(why: []u8) ?[]const u8` (602) : parse the setting; null or the refusal text (written
  into `why`).
- `pub fn hideProblem() ?[]const u8` (745) : why no command may run now, or null.
- `pub fn userHidden(abs: []const u8) bool` (835) : path (absolute or cwd-relative) is in the hide list;
  works with the sandbox off.
- `pub fn hideLinks() []const u8` (878), `pub fn hiddenInGit() []const u8` (901), `pub fn hiddenPaths()
  []const []const u8` (972).

Path rules

- `pub fn resolve(abs: []const u8, out: []u8) []const u8` (3574) : the kernel's view of a path (1.7).
- `pub fn fdPath(fd: i32, out: []u8) ?[]const u8` (3604) : `readlink("/proc/self/fd/N")`; null on error or
  when the result fills `out`.
- `pub fn absolute(path, cwd, out) []const u8` (3614) : `path` if it starts with `/` (cut to `out.len`),
  else `"{cwd}/{path}"`; `""` when that does not fit.
- `pub fn normalize(path, cwd, out) []const u8` (3727) : lexical `.`/`..` folding (1.7).
- `pub fn writable(abs) bool` (3625), `pub fn exposed(p) bool` (3649), `pub fn guardedPath(abs) bool`
  (3664), `pub fn hidden(abs) bool` (3682), `pub fn whyHidden(abs, buf) []const u8` (1115),
  `pub fn kindOf(p) u32` (2212: `statx` type bits, no link followed; 0 = not there or path of 0 or >= 4200
  bytes).
- `pub const guarded` (1132), `pub fn allowGuarded(p) void` (1433).

Session lifecycle (called by tools.zig)

- `pub fn acting() void` (1465) : something acting for the model starts (command, subagent, MCP tool).
- `pub fn begin() void` (1471) : a command starts now: `acting()`, and `ready()` again if `stale`.
- `pub fn ready() ?[]const u8` (2563) : start the session sandbox unless it runs; null or why not.
- `pub fn stop() void` (3238) : kill everything in it.
- `pub fn sweepGuarded(moved, stuck, n_stuck, back, n_back, busy) usize` (1516) : after each tool call.
- `pub fn sweepOps(report: *const fn ([]const u8, bool) void) void` (1726) : as awl ends.
- `pub fn foreground(yes: bool) void` (3144), `pub fn watchUnsaid() bool` (3150),
  `pub fn watchStopped(note: *bool) u8` (3177), `pub fn lostAt() []const u8` (2909),
  `pub fn blindBy() ?[]const u8` (3106), `pub var ended`, `pub var changed`.

Running commands (each is called **in a forked child** and never returns)

- `pub fn execIn(argv, env, cwd: [*:0]const u8, pid_fd: i32, own_group: bool) noreturn` (3360).
- `pub fn execOnce(argv, env, cwd, with_net: bool, read_only: bool) noreturn` (3410).
- `pub fn gitReady(repo: []const u8) ?[]const u8` (3446, in the parent), `pub fn execGit(argv, env, cwd)
  noreturn` (3478).
- `pub fn restrict() bool` (3343) : no_new_privs + the seccomp filter (used inside Docker).
- `pub fn envOk(name) bool` (3499), `pub fn envp(src, buf) [*:null]const ?[*:0]const u8` (3514).

Types: `pub const Args` (1874; `v: [2048:null]?[*:0]const u8`, `n`, `overflow`, `zs: ZStrings`,
`git_fd: i32 = 0`; `add`, `addAll`, private `has`, `bindIf`, `bindAt`, `mask`), `pub const ZStrings`
(3551; `z(s)` returns a NUL-terminated copy, or the literal `"/nonexistent"` and `overflow = true`).

### 1.5 Private helpers grouped by job

**String rules** (port first, exactly):

- `under(p, dir) bool` (3721): `dir.len > 0`, `p` starts with `dir`, and (`p.len == dir.len` or
  `p[dir.len] == '/'` or `dir` ends with `/`). So `under("/a/bc", "/a/b")` is false, `under(x, "")` is
  always false, `under("/x", "/")` is true. **docker.zig has its own `under`** whose last clause is
  `dir == "/"` instead of "ends with /". Keep both.
- `inHome(buf, sub)` (3717): `home + sub`, with a home of `"/"` contributing `""` (so `"/.ssh"`, not
  `"//.ssh"`).
- `absEnv(name)` (240): the variable's value if it starts with `/`, else `""`.
- `std.fs.path.dirname` semantics relied on: `dirname("/a") == "/"`, `dirname("/") == null`,
  `dirname("a") == null`, trailing slashes ignored; every call site writes `orelse "/"` or `orelse ""` or
  `orelse return/continue`; keep each fallback as written. `basename("/a/b") == "b"`.

**Kernel-view helpers:** `kindOf`, `fileId(p) ?[2]u64` (862: `{dev_major << 32 | dev_minor, ino}`, no
link followed, null when absent or `p.len >= 4200`), `readLink(p, out)` (1360: null if not a link or the
text fills `out`), `ownedBy(dirfd, name)` (484), `changeable(d)` (354: `faccessat(W_OK)` errno is not
`EROFS`, and not `EACCES` unless the folder is the user's own), `aboveStdio(rc)` (2085: an fd above 2,
re-duplicated with `F_DUPFD_CLOEXEC, 3` if it came back as 0..2).

**Settings locks:** `lockAll` (133), `lockPrompts` (201), `lockPrompt` (224), `walkSettings` (369, the
core: 1.7), `unsure` (434), `cannot` (245), `wayOut` (259), `Typed` formatter (286), `addLock` (298),
`locked` (317), `lockSum` (329), `common` (336), `open` (348), `secondName` (441), `namedIn` (451),
`wholeOk` (510), `wholeDir` (517).

**Home allowlist:** `keepPath` (554), `mount(path, how: enum{ro, rw, named})` (562), `ignored` (590),
`mountList` (1031), `findMounts` (1037), `plain` (1099), `shown` (1106), `secret` (3699), `inSecrets`
(3704), `inSessions` (3710), `ruleHidden` (3690), `rawWritable` (3641), `ownPath` (1027), `hostCache`
(2019).

**AWL_SANDBOX_HIDE:** `hideEntry` (631), `walkLinks` (660), `addHidden` (696), `linkSig` (715), `hideBad`
(731), `hideProblems` (749), `say`/`put` (779/784), `walkFailed` (789), `walkHidden` (797), `inHide`
(844), `noteIds` (870), `linksFollowed` (882), `inProject` (892), `gitKnows` (907), `hideSum` (978),
`maskHidden` (990), `hideAt` (1004), `pinHidden` (1014), `hideStart` (1232), `hideNotes` (1243).

**WSL:** `wslAdd` (1180), `findWsl` (1197), `wslDrives` (1209), `wslMasked` (1225), `wsl1` (3268),
`linuxPath` (3530).

**Git folder:** `gitPointer` (1369), `linkedGit` (1383), `isSubmodule` (1405), `made` (1421), `inRoot`
(1427), `guardedAt` (1352), `guardedMount` (2002), `gitIdentity` (2097), `gitSetting` (2145), `gitQuote`
(2160), `pinParents` (2171), `pinWorktrees` (2180), `Trees` iterator (1674), `ownConfig` (1341).

**Guarded-path bookkeeping:** `adopt` (1444), `idle` (1478), `firstKids` (1489), `linkMounted` (1497),
`moveAside` (1563).

**Unfinished git operations:** `listed` (1594), `opRuns` (1602), `opHash` (1651), `opSeen` (1655),
`opLine` (1662), `eachOp` (1706), `opsIn` (1715).

**bwrap argv:** `options` (1909), `maskAt` (2011), `hostCaches` (2034), `pin` (2061), `pinned` (2077),
`maskTmpSockets` (2227), `scanSockets` (2243), `onlySockets` (2311), `keptIn`/`kept` (2335/2341),
`maskListed` (2352), `maskSocket` (2382), `termAt` (2403), `termCovered` (2430), `termSeen` (2442),
`pinSockets` (2451), `maskTerms` (2461), `terms` (2487), `termIn` (2509), `termWatch` (2554).

**Start/stop:** `build` (2573), `dockerStart` (2733), `dockerSetup`/`dockerPrepare` (1318/1328), `probe`
(1782), `ubuntu`/`ubuntuHint` (1759/1765), `joinNs` (1870), `pinLinks` (3193), `noNestedUserns` (3222),
`gitStop` (3467), `root_z` (3485).

**Mount-table tracking:** `readTable` (2816), `mountOf` (2831), `tableSum` (2845), `lost` (2860),
`guarding` (2890), `nameLost` (2902), `unescape` (2915), `boundSum` (2927), `settle` (2939).

**Watcher process:** `watchHidden` (2987), `lookAll` (3075), `watchDir` (3084), `sayBlind` (3098),
`watchWay` (3116), `cameBack` (3128), `watchKill` (3156), `watchStop` (3161), `watchReap` (3167).

**Seccomp:** `keyFilter` (3291).

### 1.6 `setup()` step by step (keep the order)

1. `home`: `$HOME` if absolute, `resolve`d; `""` if that is not a directory.
2. `mode = $AWL_SANDBOX or "on"`; `chosen` = variable set and non-empty; `enforce = mode != "off"`;
   `backend = docker` iff `mode == "docker"` (any other value, including "on", is bwrap).
3. docker and not `paths_only`: `docker.setup()`; a returned string -> stderr `"awl: <why>\n"`,
   `exit_group(2)`.
4. `on = enforce and (docker ? docker.cli.len > 0 : exists("/usr/bin/bwrap"))`; `missing = enforce and
   !on`.
5. `no_net = ($AWL_NETWORK == "off")`; `net = !no_net and ($AWL_SANDBOX_NET or "off") == "on"`.
6. `root` = copy of the argument (cut to 4096); `sessions = session.dirPath() or ""`;
   `keep_sockets = $AWL_SANDBOX_SOCKETS or ""`.
7. `hideStart()` -> `findHidden`; a refusal -> stderr `"awl: " + why + "\n"`, `exit_group(2)`.
8. `hide_n > 0 and !enforce` -> stderr exactly
   `awl: AWL_SANDBOX_HIDE: with AWL_SANDBOX=off read, write and edit refuse the hidden paths, but the model's commands can still read them\n`
   (tests/nosandbox.sh greps `AWL_SANDBOX_HIDE.*commands can still read`).
9. `gitdir = ""`; if `enforce`: `findWsl()`, then `findMounts()`.
10. `<root>/.git`: a regular file -> `gitdir = linkedGit(dotgit)`; anything else that exists -> `d =
    resolve(dotgit)`; `gitdir = d` if `writable(d)` and `d` is a directory.
11. `hide_n > 0` -> `hideNotes(repo = .git exists)`: `hide_git = gitKnows()` (only when a repo), then
    stderr `"awl: <hideLinks()>\n"` and `"awl: <hide_git>\n"` (each only if non-empty), then if `on` and
    `hideProblem()`: `"awl: <why>\n"`.
12. `ownConfig()`: `in_config[0]` = resolved `sys.configPath("awl")` equals `root`; `[1]` same for
    `sys.homeConfig("awl")`.
13. For each guarded entry `g`: reset `absent/had/away/links`; `p = guardedAt(g)` or skip; skip when `!on`
    or (no `.git` at all and `g` starts with `/.git` or is `/HEAD`); `absent = !made(g, p)`; `had =
    !absent`; if `p` is a symlink, `links[i] = readLink(p)` (stored in `links_b`).
14. `ops_n = 0; ops_full = false; eachOp(record = true, null)`.
15. docker, `on`, not `paths_only`: `docker.prepare(sessions)` (result ignored here; said later).

### 1.7 The algorithms that must be bit-exact

**`normalize(path, cwd, out)`** : segments of `cwd` (only if `path` is not absolute) then of `path`,
split on `/`; empty and `.` dropped; `..` pops (saturating: never above root); at most 256 kept; joined
as `/a/b`; a segment that would overflow `out` ends the output there; empty result is `/`.
Unit test: `normalize("../a/./b/../c", "/p/x") == "/p/a/c"`, `normalize("/tmp/../etc/passwd", "/p") ==
"/etc/passwd"`.

**`resolve(abs, out)`** (3574) : not `realpath`. Loop with `cut = abs.len`:
1. `head = abs[0..cut]` (or `/` when `cut == 0`). Try `open(head, O_PATH|O_CLOEXEC)` (follows links).
2. If it opens: `readlink("/proc/self/fd/N")` into an 8192 buffer (error -> return `"/nonexistent"`);
   append `rest = abs[cut..]` (if the link text is exactly `/` and rest is non-empty, start from empty so
   there is no `//`); if longer than 8192 -> `"/nonexistent"`; return `normalize(that, "/", out)`.
3. If it does not open: when `cut == 0` return `normalize(abs, "/", out)`; when `cut == abs.len` (the
   leaf itself is missing) and `readlink(abs)` **succeeds** (a dangling symlink) return `"/nonexistent"`;
   then `cut = lastIndexOf('/')` in `abs[0..cut]` (or 0) and repeat.

Consequences the suites rely on: `link/../x` resolves the way the kernel would (the link is followed
before `..`), a dangling symlink or an unreadable path is the literal string `/nonexistent` (several
callers compare against that literal: `inHide`, `terms`, `termIn`), a missing tail is appended lexically.
A path opened with `O_PATH` on a deleted file reads back `"... (deleted)"`: left as is.

**`walkSettings(p, at, make)`** (369) : walks an absolute path one component at a time the way the kernel
would, tracking `could` ("commands could change this component"). Returns `Settings{path, kind, open}` or
null after `cannot()` set `lock_why`. Rules, in order per component:
- strip leading `/` from `rest`; `here = at[0..n]` or `/`.
- If the current kind is a directory, `fileId(root)` exists, `here` is not under `root`, and
  `fileId(here) == fileId(root)`: refuse with `two_mounts` (the project under another name, a bind
  mount).
- `rest` empty: return `{here, kind, could}`.
- `.` is skipped. `..`: allowed only if `!could` or `under(root, here)` or some lock is under `here`;
  else refuse `is followed by ".." and in a folder commands can write`; then pop one component and
  `could = n > 0 and open(dirname(at[0..n]) or "/")`.
- else `could = open(here)`; append `/name` (over 4096 -> `is too long`); `kind = kindOf(...)`.
- `could` and (kind 0 or symlink): `could = changeable(parent)`.
- kind 0 and `could` and `make`: `mkdirat(path, 0o700)`; still absent -> refuse `cannot be made, in a
  folder commands can write`.
- symlink: if `could` refuse `is a link in a folder commands can write`; else `hops += 1`; read the link
  text (4096); empty, more than 40 hops, or text + rest too long -> return `{path: the link, kind: 0,
  open: false}` ("leads nowhere, and stays so"); otherwise the remaining path becomes `text + rest`,
  `n = 0` if the text is absolute else the parent's length, `kind = dir`, `could = n > 0 and
  open(dirname(at[0..n]) or "/")`.
- not a directory and more path follows: if `could` and kind 0 and it fits and the rest has no `..`,
  append the rest to the path (so the message names the file to create); if `could` refuse with
  `not_there` (kind 0) or `is no folder, in a folder commands can write`; else return `{path, 0, false}`.
- `open(d)` = `(rawWritable(d) or under(d, gitdir)) and !locked(d)`.

The unit test table at 4092-4104 (11 cases) is the specification; port it verbatim.

**`lockAll` iteration** (133): (a) for `own` in `{false, true}` with route `r`: skip if `loose[r]`;
`d = own ? homeConfig("awl") : configPath("awl")`; `walkSettings(d, make = true)`; if a directory, `open`,
neither containing the project nor the home -> `addLock`. (b) `AWL_MCP` (absolute, not `common`,
`plainFile`): walk it; lock its folder when `open(d) and !common(d) and !under(root, d) and !under(home, d)
and !under(sessions, d) and (!under(d, root) or root == home)` and no rw mount is under `d`. (c) `i in
0..8`: files `mcp.json`, `accounts.json`, `trusted` under `configPath` (i 0..2) and `homeConfig` (3..5),
then `AWL_MCP` (6), `AWL_ACCOUNTS` (7); `lock_new` is `echo '{"mcpServers":{}}' >`, `echo '{}' >`,
`touch ` by `i % 3`; `lock_route = min(i / 3, 2)`; details at 173-194 (creating the file with
`O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC, 0o600` and contents `{"mcpServers":{}}\n`, `{}\n`, `` when
the project is awl's config folder). (d) `lockPrompts`: `awl/SYSTEM.md`, `awl/APPEND_SYSTEM.md` (must),
`awl/AGENTS.md`, `awl/GEMINI.md` (may) under both config roots.
`lockSettings` loops `lockAll` and on failure sets `loose[route] = true` when the config root is in
`/tmp` or a cache (`common`), else returns the reason.

**`mount(path, how)`** (562): the ten ordered rules there decide the whole home allowlist; the unit test
"the home folder is an allowlist" (3850) lists 14 shown and 11 hidden paths for one environment. Port the
function line by line and the test verbatim.

**`findMounts`** (1037) order: secrets resolved (`secrets_at[i]` kept only when the path is not a link, or
the link does not lead to a folder that contains the home or the project); `closed = home.len > 1 and
!under(home, root) and !under(home, "/tmp")`; entries of `AWL_SANDBOX_WRITE` / `AWL_SANDBOX_HOME` that are
not absolute -> `ignored()`; one that resolves to a folder containing the home -> `closed = false`;
`mountList(write, rw)`; each cache rw; `mountList(show, named)`; stop if `!closed`; tools ro; configs ro if
`plain`; `vars` ro (`NAME/sub`: each `:`-entry of `$NAME` + `/sub`); every `PATH` entry ro; for each PATH
entry: basename `shims` -> its parent ro; basename `bin` and parent is not the home -> `<parent>/lib` ro.

**`options(a, with_net)`** (1909): the argv, in this order (each `bindIf/bindAt` only if the source
exists):
1. `bwrap --unshare-user --unshare-pid --unshare-ipc --new-session --die-with-parent` [`--unshare-net`
   unless `with_net`] `--ro-bind / / --dev /dev --proc /proc --bind /tmp /tmp`
2. `--ro-bind /dev/null /proc/keys`, same for `/proc/key-users` (if they exist)
3. `maskTmpSockets`: `--tmpfs /tmp/.X11-unix`, `/tmp/.ICE-unix`; `scanSockets("/tmp", depth 1)`;
   `scanSockets("/run", 3, mine)`; `/var/run` too when it does not resolve under `/run`
4. `--tmpfs /run/user/<uid>` (if it exists); `--tmpfs <each wsl mask>`
5. `closed`: `--tmpfs <home>`, then `gitIdentity` (`--ro-bind-data <fd> <home>/.gitconfig`)
6. ro mounts (`--ro-bind real at`); `--bind root root`; rw mounts (`--bind real at`)
7. `rw = ro_root ? "--ro-bind" : "--bind"`; `pinSockets`; `pinHidden(rw)`; `pinParents` for each guarded
   path outside the git folder; `mkdirs(sessions)`; `pin(sessions)`
8. `pin(lock)` for all locks, then `--ro-bind lock lock` for each (except the whole-hidden config folder)
9. secrets: `maskAt` at their own path (if `ownPath`) and at every mount that shows them; then
   `--ro-bind` again for `named` mounts that are secrets
10. sessions: `--tmpfs <sessions>`, `--ro-bind <view_path>`; `extra_rw`: `--bind`
11. `.git` a file: `--ro-bind`; `gitdir`: `pinParents`, `<rw> gitdir`, (`.git` a file: `--ro-bind
    gitdir/modules`), `pinWorktrees`; `ro_root` and `gitdir/lfs` a directory: `--tmpfs`
12. each guarded path but `/.git`: `pinParents`, `--ro-bind`
13. `hostCaches`, `maskTerms`, `maskListed`, `maskHidden` (last)
14. `--remount-ro <wsl mask>` (those not `shown`); `closed`: `--remount-ro <home>`; `ro_root`:
    `--remount-ro <root>`

`build()` appends `--seccomp <fd> --info-fd <fd> -- /bin/sh -c "echo ready; exec /usr/bin/sleep infinity"`.
A mask is `--tmpfs at` for a directory, `--ro-bind /dev/null at` for anything else that exists.
`--perms NNNN` (4 octal digits, `{o:0>4}`) precedes a `--tmpfs` that keeps a folder's mode.
`Args.has(s)` and `pinned(a, d)` scan the argv built so far (linear): the argv is also the working set.
A `Vec<str>` plus the same scans is fine (at most 2040 entries); do not "optimise" with a set unless the
semantics of `pinned` (how == `--bind`/`--ro-bind` two entries before a matching **third** entry) and
`has` (any entry equal) are kept apart.

**`build()`** (2573) : the start sequence.
1. Not the git sandbox: `adopt()` if `quiet`; mark `away` for had-but-gone guarded paths; `lost()`;
   `terms(null, -1)` if a holder runs; if `stale` or a lost mount or a new terminal socket: reap the
   watcher, set `ended` (`.replaced` / `.restarted` / `.terminal` / `.no`, see 2584-2585), `stop()`.
2. A holder runs: `wait4(WNOHANG)` says it lives, and `hide_sum == hideSum()`, `lock_sum == lockSum()`,
   `hideProblem() == null` -> return null (reuse). Else `stop()`.
3. `hideProblem()` -> return it. `lockSettings()` -> return it.
4. `locks_are = lockSum()`, `sum = hideSum()`, `noteIds()`, `options(a, net)`, `files = boundSum(a)`.
5. docker -> `dockerStart(a, sum, files)`.
6. `sfd = memfd_create("seccomp", MFD_CLOEXEC)` moved above fd 2; write the filter bytes (`n * 8` bytes,
   native endian); `lseek 0`. Failure: `wsl1()` text or `"the sandbox did not start: memfd_create failed"`
   / `"...memfd write failed"`.
7. `pipe2(O_CLOEXEC)`; write end moved above 2 (`info`). Failures return `"pipe failed"`.
8. overflow -> the "too many paths" message. `fork` failure -> `"fork failed"`.
9. Child: `setsid()`; stdin `/dev/null`; stdout and stderr = `info`; clear `FD_CLOEXEC` (`fcntl(F_SETFD,
   0)`) on `git_fd`, `sfd`, `info` when > 2; `sys.on_quit = null`; `drainSignals()`; `unblockAll()`;
   `execve(bwrap, argv, empty env)`; `exit_group(127)`.
10. Parent reads the pipe: poll 50 ms steps, up to 20 s and 1024 bytes, until `"ready\n"`; each idle step
    `wait4(holder, WNOHANG)`; if the holder died: `kill(-holder, KILL)`, `holder = 0`, drain with poll 0.
11. No `ready\n`: `stop()`; `wsl1()` text if WSL1; `unstarted = waited < 20 s`; return
    `"the sandbox did not start: <first 300 bytes of what bwrap said, trimmed of " \r\n", or "bwrap
    exited"><ubuntu hint>"`.
12. Find `"child-pid":` in the text; digits after it (within 16 bytes, trimmed of `" ,}\n"`); failure ->
    `"the sandbox did not start: <msg or bwrap exited>"` / `"...: no pid"`.
13. `pidfd_open(child)` (failure: `"...: pidfd_open failed"`); `noNestedUserns()` (failure: `"...: cannot
    turn off user namespaces inside it"`); `pinLinks(child)`; not the git sandbox: `settle(a, files)`.
14. `gen +%= 1` (wrapping u32); `hide_sum = sum`; `lock_sum = locks_are`; not the git sandbox:
    `watchHidden(sum)` (failure: `stop()` and `"...: awl could not start the process that watches its
    read-only and hidden files"`).
`ready()` calls `build()` and, if it failed with `unstarted` set, calls it once more.

**`settle`** (2939): read `/proc/self/fdinfo/<pidfd>`, take the number after `"\nPid:\t"`, open
`/proc/<that>/mountinfo` (kept open as `table`), `readTable(table_was)`, `table_sum`, `init_pid`, `kids =
firstKids()`, rebuild `guards` (each guarded path and its `guardedMount`, NUL-terminated), map `Shared`.
OK when `table >= 0 and table_sum != 0 and files == boundSum(a)`; else `stop()` and `build()` again, at
most 3 more times, then `"the sandbox did not start: awl cannot tell which of its files are read-only
(/proc, or a file that changes all the time)"`.

**`mountOf(line)`** (2831): fields of a mountinfo line split on single spaces: `[0]` id, `[3]` root
within the filesystem (`from`), `[4]` mount point (octal-escaped; `unescape` turns `\ooo` into a byte
only when 3 octal digits follow and parse as u8). The line counts when: (`from == "/"` and the mount
point is a covered tmux folder) or not ((`from == "/"` and not `locked(at)`) or not (`rawWritable(at)` or
`under(at, gitdir)`) or (`from == "/null"` and not `secret(at)`)).

**Watcher** (`watchHidden`, 2987): forked child that never execs. `prctl(PR_SET_PDEATHSIG, SIGKILL)`;
`setsid()`; `fcntl(pidfd, F_DUPFD, 5)` then `dup2(.., 3)`; the table fd to 4; `close_range(5, max)`
(fallback: close 5..1023); `inotify_init1(0)` (failure: "blind", poll every 50 ms; with hidden paths ->
kill and exit 3); one watch per hidden path on its nearest existing parent with
`IN_CREATE|IN_DELETE|IN_MOVED_FROM|IN_MOVED_TO|IN_DELETE_SELF|IN_MOVE_SELF|IN_DONT_FOLLOW|IN_ONLYDIR`;
`watchWay` (IN_MOVED_FROM on each writable ancestor) for guards and locks; then loop: rate limit (sleep
until `seen + clamp(10 * (seen - last), 2 ms, 5 ms)`), `poll([inotify POLLIN, table POLLPRI], -1 or 50
ms)`, read events (`struct inotify_event {i32 wd; u32 mask; u32 cookie; u32 len; char name[len]}`),
kill-and-exit rules at 3060-3066, `lookAll`. `watchKill(code)`: `pidfd_send_signal(3, SIGKILL)`,
`exit_group(code)`. **Exit codes are the protocol**: 3 a hidden path changed, 4 a guarding mount lost,
5 a terminal's new socket, 6 a guarded path came back. The parent reads them with `wait4` in `watchReap`
(`status & 0x7f == 0` -> `watch_fired = status >> 8`).

**`execIn`** (3360), in the forked child of tools.zig:
1. docker -> `docker.execClient(...)`.
2. `prctl(PR_SET_DUMPABLE, 0)`.
3. `setns(pidfd, joinNs())` where `joinNs` = `CLONE_NEWUSER|NEWNS|NEWNET|NEWPID` minus `NEWNET` when
   `net`. Failure: stderr `"awl: could not enter the sandbox (<errno name>)\n"` (Zig `@tagName`, e.g.
   `PERM`), `exit_group(126)`.
4. `fork()` (the PID namespace only applies to children). Failure: exit 126.
5. Grandchild: `setpgid(0,0)` if `own_group`; if `pid_fd >= 0` write `getpid()` in decimal (the pid
   **inside** the sandbox) and close it; `PR_SET_PDEATHSIG SIGKILL`; `PR_SET_NO_NEW_PRIVS` (failure:
   `"awl: could not set no_new_privs in the sandbox\n"`, 126); `seccomp(SECCOMP_SET_MODE_FILTER, 0,
   &prog)` (failure: `"awl: could not shut the kernel keyring off in the sandbox (seccomp)\n"`, 126);
   `chdir(cwd)` else `chdir(root)`; `prctl(PR_CAPBSET_DROP, c)` for c in 0..63; `execve(argv[0], argv,
   env)`; `exit_group(127)`.
6. The waiter (middle process): `close_range(0, max)` (fallback: close 0..1023); `wait4` (retry on
   EINTR); exit with `status >> 8` or `128 + signal`.

**`sweepGuarded`** (1516) and `adopt` (1444): the state machine over `absent/had/away/links/quiet/stale`.
Port the two functions and `build()`'s first block together; `tests/lib.sh`'s `saved`, `relinked` and
`kept` helpers (about 60 scenarios in sandbox.sh) are the specification.

**`moveAside(p)`** (1563): up to 4 tries; target `<p>.awl-refused` first, then
`<p>.awl-refused-<hex of 8 random bytes as a little-endian u64, lowercase, no padding>`;
`renameat2(RENAME_NOREPLACE)`; on `EINVAL` (filesystem without flags) plain `renameat` only if the target
does not exist.

**`opRuns`** (1602): the rules for `rebase-merge/{git-rebase-todo,strategy,strategy_opts}` and
`sequencer/opts`; see the function, it is self-contained (about 50 lines) and exact.

### 1.8 OS facilities

Syscalls (all raw in Zig; numbers below are from memory for the ones glibc may not wrap, **UNVERIFIED,
check against the kernel headers**): `statx` (332 x86_64 / 291 aarch64), `getdents64` (217 / 61),
`readlink`, `readlinkat` (with an empty path on an `open_tree` fd), `open`, `openat`, `mkdir`, `mkdirat`,
`unlink`, `rename`: `renameat`, `renameat2` (316 / 276), `faccessat`, `access`, `getcwd`, `lseek`,
`pread`, `fcntl` (`F_DUPFD`, `F_DUPFD_CLOEXEC`, `F_SETFD`), `dup2`, `pipe2`, `poll`, `nanosleep`,
`getrandom`, `getpid`, `getuid`, `fork`, `execve`, `exit_group`, `wait4`, `waitid` (test only), `kill`,
`setsid`, `setpgid`, `chdir`, `prctl` (`PR_SET_PDEATHSIG`, `PR_SET_DUMPABLE`, `PR_SET_NO_NEW_PRIVS`,
`PR_CAPBSET_DROP`), `mmap` (private anonymous; shared anonymous), `memfd_create` (319 / 279),
`pidfd_open` (434 both), `pidfd_send_signal` (424 both), `setns` (308 / 268), `seccomp` (317 / 277),
`close_range` (436 both), `inotify_init1`, `inotify_add_watch`, `ioctl(fd, 0xb701)` (`NS_GET_USERNS`,
returns an fd), `open_tree` (428 both; flags `OPEN_TREE_CLONE 1 | OPEN_TREE_CLOEXEC 0x80000 |
AT_SYMLINK_NOFOLLOW 0x100`), `move_mount` (429 both; flag `MOVE_MOUNT_F_EMPTY_PATH 4`), and in tests
`socket`/`bind` (AF_UNIX), `symlink`, `rmdir`.

`statx` fields read: `mode`, `nlink`, `uid`, `ino`, `dev_major`, `dev_minor`, `btime`/`ctime` (and
`mask & STATX_BTIME`), `rdev_major`/`rdev_minor` (docker). `linux_dirent64`: `u64 ino; i64 off; u16
reclen; u8 type; char name[]` (name at offset 19), read from an 8-aligned byte buffer.

Files read: `/proc/self/fd/N` (readlink), `/proc/self/fdinfo/N`, `/proc/<pid>/mountinfo`,
`/proc/<pid>/task/<pid>/children`, `/proc/<pid>/ns/mnt`, `/proc/net/unix`, `/proc/mounts`,
`/proc/sys/kernel/osrelease`, `/proc/sys/kernel/apparmor_restrict_unprivileged_userns`; written:
`/proc/sys/user/max_user_namespaces` (`"0"`, from a child that `setns`'d into the sandbox's user and
mount namespaces). Existence checks: `/usr/bin/bwrap`, `/proc/keys`, `/proc/key-users`, `/run/WSL`,
`/mnt/wslg`, `/run/user/<uid>`, `/tmp/.X11-unix`, `/tmp/.ICE-unix`, `/var/run`, `/dev/null`.

Programs run: `/usr/bin/bwrap` (holder, probe; empty environment), `/usr/bin/git` (twice, outside the
sandbox, `childEnvp`): `git -c core.fsmonitor=false --no-optional-locks -C <root> ls-files -z -t -c -o
--directory --exclude-standard -- ":(literal)<path>"...` and `git config --includes --show-scope --null
--get-regexp '^(user\.(name|email)|init\.defaultbranch|core\.(excludesfile|attributesfile|autocrlf|eol)|safe\.directory|filter\..*)$'`;
inside the holder `/bin/sh` and `/usr/bin/sleep`; `mkdir` of tmux's folder `/tmp/tmux-<uid>` (0700).

Environment variables: `AWL_SANDBOX` (on/off/docker), `AWL_SANDBOX_NET`, `AWL_NETWORK`,
`AWL_SANDBOX_WRITE`, `AWL_SANDBOX_HOME`, `AWL_SANDBOX_HIDE`, `AWL_SANDBOX_SOCKETS`, `AWL_MCP`,
`AWL_ACCOUNTS` (paths only), `HOME`, `XDG_CONFIG_HOME`, `PATH`, the 19 `vars`, `TMUX`, `TMUX_TMPDIR`,
`HERDR_SOCKET_PATH`, `HERDR_CLIENT_SOCKET_PATH`.
(`tests/lint.sh` greps `getenv("AWL_...")` in `src/*.zig` and compares with docs/settings.md and `awl -h`:
see 3.6.)

Wire formats: bwrap's `--info-fd` JSON (`{"child-pid": N, ...}`, only that key is read) followed by the
holder's `ready\n` on the same pipe; `git ls-files -z -t` records (`"H path\0"`, `"? path\0"`); `git config
--show-scope --null` records (`scope\0key\nvalue\0`); mountinfo lines; `/proc/net/unix` lines (the path is
everything after the first `" /"`).

### 1.9 Tables (copy verbatim from the source; counts for checking)

- `secrets` (17): `/.ssh /.gnupg /.aws /.config/gh /.config/gcloud /.gemini /.local/state/omarchy
  /.password-store /.local/share/keyrings /.docker /.kube /.netrc /.git-credentials /.npmrc
  /.cargo/credentials.toml /.cache/huggingface/token /.cache/huggingface/stored_tokens`
- `caches` (4): `/.cache /.npm /.cargo/registry /go/pkg`
- `host_caches` (4): `/.cache/zig /.cache/pre-commit /.cargo/registry/src /go/pkg/mod` (index 0, zig's,
  is swapped for `<dir>/awl-sandbox/zig`)
- `tools` (16), `configs` (2), `vars` (19): lines 533, 536, 539.
- `guarded` (19): `/.git /.git/config /.git/config.worktree /.git/hooks /.git/commondir /HEAD /AGENTS.md
  /GEMINI.md /.agents /mise.toml /.mise.toml /mise.local.toml /.mise.local.toml /.mise /.config/mise
  /.config/mise.toml /.config/mise.local.toml /SYSTEM.md /APPEND_SYSTEM.md`. `options` iterates
  `guarded[1..]`; index 0 must stay `/.git`. tools.zig indexes arrays of `guarded.len`.
- `env_exact` (50 names, line 3494), `env_prefix` `LC_ MISE_ __MISE_ ASDF_`, `env_deny` `TOKEN KEY SECRET
  PASS AUTH CRED COOKIE SESSION` (case-insensitive substring; checked first), and `__MISE_DIFF` denied.
- `plain_steps`, `own_strategies` (1591-1592).
- `termAt` (2403): index -> 0 `$XDG_CONFIG_HOME/herdr`, 1 `~/.config/herdr`, 2 `$TMUX_TMPDIR/tmux-<uid>`,
  3 `/tmp/tmux-<uid>`, 4 `$HERDR_SOCKET_PATH`, 5 `$HERDR_SOCKET_PATH` with a trailing `.sock` removed +
  `-client.sock`, 6 `$HERDR_CLIENT_SOCKET_PATH`, 7 `$TMUX` cut before its last two commas. Variables that
  are not absolute give null (index 1 and 3 need no variable).

### 1.10 The seccomp filter as data (no comptime needed)

`struct sock_filter { u16 code; u8 jt; u8 jf; u32 k; }` (8 bytes). Opcodes: `LD = 0x20` (load word at
absolute offset k: 0 syscall number, 4 arch, 16 low word of arg 0), `JEQ = 0x15`, `AND = 0x54`, `RET =
0x06`. `ALLOW = 0x7fff0000`, `DENY = 0x00050001` (`SECCOMP_RET_ERRNO | EPERM`). AF_VSOCK = 40.

Numbers (these literals are in the unit test at 4002-4003, taken from the kernel headers):

| | native AUDIT_ARCH | add_key, request_key, keyctl | socket | compat AUDIT_ARCH | compat keys | compat socket | socketcall |
|---|---|---|---|---|---|---|---|
| x86_64 | 0xc000003e | 248, 249, 250 | 41 | 0x40000003 (i386) | 286, 287, 288 | 359 | 102 |
| aarch64 | 0xc00000b7 | 217, 218, 219 | 198 | 0x40000028 (arm) | 309, 310, 311 | 281 | none |

`io_uring_setup/enter/register` = 425, 426, 427 on all four ABIs. `bad` = the 3 key calls then the 3
io_uring calls.

x86_64 program (28 instructions; `arg = 24`, `allow = 26`, `deny = 27`); `(code, k, jt, jf)`:

```
 0 LD  4
 1 JEQ native            jt 0  jf 10      -> 12 when not native
 2 LD  0
 3 AND 0xbfffffff                           (x32 = x86_64 numbers | 0x40000000)
 4..9  JEQ bad[i] (native)  jt deny-pc-1  jf 0     (pc 4: jt 22 ... pc 9: jt 17)
10 JEQ socket(native)    jt arg-11 (13)  jf 0
11 RET ALLOW
12 JEQ compat            jt 0  jf allow-13 (13)
13 LD  0
14..19 JEQ bad[i] (compat)  jt deny-pc-1  jf 0     (pc 14: jt 12 ... pc 19: jt 7)
20 JEQ socket(compat)    jt arg-21 (3)   jf 0
21 JEQ socketcall(102)   jt 0  jf allow-22 (4)
22 LD  16
23 JEQ 1 (SYS_SOCKET)    jt deny-24 (3)  jf allow-24 (2)
24 LD  16
25 JEQ 40 (AF_VSOCK)     jt deny-26 (1)  jf 0
26 RET ALLOW
27 RET DENY
```

aarch64 program (25 instructions; `arg = 21`, `allow = 23`, `deny = 24`): identical 0..19 with its own
numbers and jump distances computed from the same formulas, then `20 JEQ socket(compat) jt 0 (arg-21) jf
2 (allow-21)`, `21 LD 16`, `22 JEQ 40 jt 1 jf 0`, `23 RET ALLOW`, `24 RET DENY`.

Port `keyFilter(arch)` as a runtime function with the formulas (jump targets are relative to the next
instruction) and port the unit test's 30-line BPF interpreter with every assertion; it runs both
architectures' tables on any host. The bytes are used two ways: written to a memfd for `bwrap --seccomp
FD` (raw array, native endian), and passed to `seccomp(2)` as `struct sock_fprog { u16 len; (pad) ;
sock_filter *filter; }` (16 bytes on 64-bit). The other agent's probe `probes/sys/p6` does the second
through a C shim (`awl_seccomp(const struct sock_filter*, size_t)`); in a no-C-shim build use
`syscall(SYS_seccomp, 1, 0, &prog)` or `prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog)` (UNVERIFIED in
Blood).

### 1.11 Byte-exact outputs

Model-facing and user-facing strings; the suites grep fragments of most of them (counts from `grep -cF`
over tests/: `AWL_SANDBOX_HIDE: ` 19 in sandbox.sh + 4 in tui.py; `awl-refused` 12 + 2 in e2e.sh; `second
name` 3 + 5; `is not there, in a folder commands can write` 5 in e2e.sh; `AWL_SANDBOX_HOME=` 13 + 8;
`the sandbox did not start` 2 in nosandbox.sh + 2 in docker.sh; `cannot start here`, `/usr/bin/bwrap is
missing` 2 each in nosandbox.sh; `docs/ubuntu.md` 1; `WSL1` 11 in wsl.sh). Copy every literal from the
source; the ones built from pieces:

- `describe` (1739): `"sandbox:{in_docker} writes only to the project{wide}, {tmp} and caches;{closed}{hid}
  network {net}"` with
  - `in_docker` = `" commands run in a Docker container of the image {image}{", " if arch}{arch} (its
    programs, not the host's; the project and the folders awl shows are at their host paths);"` or `""`
  - `wide` (root == home or root == "/") = `" (which is your whole home folder: start awl inside a project
    to narrow it)"`
  - `tmp` = `"a /tmp of its own"` (docker with AWL_SANDBOX_TMP) or `"/tmp"`
  - `closed` = `" the rest of the home folder is hidden except toolchains and AWL_SANDBOX_HOME paths;"`
  - `hid` = `" {n} path{s} the user hid (AWL_SANDBOX_HIDE) cannot be read or changed (a hidden file is a
    device, a hidden folder empty): git commands that touch one fail; add files to git by name, and never
    remove a hidden path from git or the index;"`
  - `net` = `"on"` | `"off (AWL_NETWORK=off: a command with network: true is refused)"` | `"off (bash
    network: true asks the user for one command)"`
  - `missing` -> `missingWhy()`; `!on` -> `"sandbox off"`; overflow fallback `"sandbox: on"`.
- `missingWhy` (1844): docker: `"no sandbox: AWL_SANDBOX=docker and the docker CLI is not at
  /usr/bin/docker or /usr/local/bin/docker (install Docker, or AWL_SANDBOX=off)"`; bwrap: `"no sandbox:
  install bubblewrap to let the model run commands (or AWL_SANDBOX=off)"`.
- `unusable` (1748-1755): `"the model's commands run in a bubblewrap sandbox and /usr/bin/bwrap is missing
  (install bubblewrap)"`; `"the model's commands run in a bubblewrap sandbox, which cannot start here
  ({w}{ubuntu})"` where `w` is the probe's text without a leading `"the sandbox did not start: "`.
- `ubuntuHint`: `". Ubuntu may be blocking bubblewrap, until its own AppArmor profile for it is loaded once
  with sudo: https://github.com/AstralDrift/awl/blob/main/docs/ubuntu.md"` when the sysctl file starts
  with `1` and the message contains `ermission denied` or `not permitted`. **The URL names the upstream
  repository**: a fork must decide whether to keep it (unit test and nosandbox.sh check only the
  `docs/ubuntu.md` suffix).
- `probe`: `"bwrap did not finish in 20 s{": " + msg}"`, the trimmed message itself, `"bwrap exited without
  saying why"`.
- `wsl1` (3272): one long literal.
- `whyHidden` (1119-1121): three literals; the middle one ends `AWL_SANDBOX_HOME={normalize(abs)}` (the
  path **as given**, never the resolved one; unit test checks the suffix), fallback `"is hidden: it is in
  the home folder"`.
- `cannot` (245): `"{p} {what}.\nA command could use it to change awl's own settings, which {does}.\n"` +
  `wayOut`, `does` = `"instruct every later run"` when `lock_of` ends with `SYSTEM.md`, else `"start
  programs outside the sandbox"`. `wayOut` (259-282): nine variants; shell paths go through `Typed`: left
  bare when every byte is ASCII alphanumeric or one of `/._-+,@%`, else wrapped in single quotes with `'`
  written as `'\''`.
- `hideBad`: `"AWL_SANDBOX_HIDE: {entry} {what...}; awl does not start with part of the list"`.
  `findHidden` with a problem: `"{problem}; awl does not start until then"`.
- `say`: each problem is prefixed `"AWL_SANDBOX_HIDE: "` (first) or `"; AWL_SANDBOX_HIDE: "` (later).
  Problem texts at 753, 758, 763, 770, 790, 808.
- `linksFollowed`: `"AWL_SANDBOX_HIDE: links followed (where they lead is hidden too): {a} leads to {b}, {c}
  leads to {d}"` with project-relative names.
- `gitKnows` (964-967): `"AWL_SANDBOX_HIDE: " + ["git tracks {names}: its history is readable. "] +
  ["{names} is|are not in .gitignore. "] + "git add -A, commit -a, stash and reset --hard fail on a hidden
  path in the sandbox: list it in .gitignore"`; `are` iff the list contains `", "`.
- `ignored`: stderr `"awl: {NAME}: {entry} {why}; ignored\n"` (sandbox.sh greps `; ignored` and `is not an
  absolute path`).
- `gitSetting`: `[section]` or `[section "sub"]`, newline, tab, `key = "value"`, newline; quoting `"` and
  `\` with a backslash, newline as `\n`. Unit test has two exact cases.
- `scratch`: `"{dir}/.awl-{pid}-{name}"`.
- `execIn`/`restrict`/`execOnce` stderr lines (1.7) and exit codes 126 / 127 / `128 + signal`.
- Container gitconfig data file: `"{sessions}/.awl-{pid}-docker-gitconfig"`.
- Octal modes: exactly 4 digits zero-padded (`0700`, `1777`).
- tmux folder created `0o700`; `mkdirat(.., 0o700)` for config folders; settings files `0o600`;
  `config.worktree` `0o644`.

### 1.12 Zig techniques that need thought

- **comptime**: `keyFilter(comptime cpu)` builds the BPF table at compile time using `@field(N, name)`
  over a tuple of names and `std.os.linux.syscalls.{X64,X86,Arm64,Arm}`; `@compileError` for other
  architectures. Replace with the literal table in 1.10 chosen at runtime (`uname` or a build constant).
- **`inline for` over a heterogeneous tuple**: only in docker.zig `setup` (section 2).
- **`extern struct`**: `SockFilter`; the anonymous `extern struct { len: u16, filter: [*]const SockFilter }`
  for `sock_fprog`. In Blood `@repr(C) @derive(Copy) pub struct`.
- **Pointer casts into byte buffers**: `*align(1) linux.dirent64` over a `[4096]u8 align(8)`;
  `*const linux.inotify_event` over a 32 KiB aligned buffer with `ev.getName()`; `@ptrFromInt(mmap rc)` to
  `*HideMem`, `*Shared`, `*Mem`. In Blood decode the records by hand from a `[u8]` (`u16` at offset 16 for
  `reclen`, byte 18 `d_type`, name from 19 to NUL; inotify: `i32 wd` at 0, `u32 mask` at 4, `u32 len` at
  12, name at 16).
- **Sentinel-terminated things**: argv is `[2048:null]?[*:0]const u8` whose strings live in `ZStrings`;
  `std.mem.span` to get a slice back; `sys.z` for a temporary NUL-terminated copy on the stack;
  `std.fmt.bufPrintZ`. In Blood build `Vec<str>` and convert once at `execve` (the `@ptr argv: [u64]`
  pattern in `blood-sys-binding.blood`); **the strings must outlive the conversion in the forked child**.
- **Slices into fixed arenas** (`mounts_b`, `locks_b`, `hide_b`, `wsl_b`, `links_b`) and **slices into the
  environment** (`keep_sockets`, `absEnv` results, `lock_of`): become owned `str`.
- **Returned slices into function statics** (`unusable`, `probe`, `build` error text, `root_z`,
  `linuxPath`): become owned `str`. `envp()` returns a pointer array mixing the original environment
  strings and one static rewritten `PATH=`: build a `Vec<str>`.
- **`defer`/errdefer**: plain `defer close(fd)` everywhere; `defer quiet = still` and `defer if (n_back.* >
  0) stop()` in `sweepGuarded` (run in reverse order: `stop()` first, then `quiet = still`); `defer
  lock_of = ""` in `lockAll`; `defer { restore saved; extra_rw = ""; }` in `gitReady`. Blood has `defer`
  ("runs on structured exits; traps skip it").
- **Tuple destructuring assignment** for save/restore (3455-3473).
- **Labeled loops / `for ... else`**: `next: while` with `continue :next` (2872), `for (...) {...} else
  return` (3195, 290, 2496).
- **Wrapping and saturating arithmetic**: `gen +%= 1`, `sum +%= ...`, `n -|= 1`, `a.n -| 2`.
- **Optional/error idioms**: `orelse`, `catch`, `if (x) |v| ... else |_| {}`.
- **`noreturn` functions in a forked child** that go on running awl's own code after `fork()` without
  `exec`: the watcher (minutes), the waiter in `execIn` (as long as the command), `pinLinks` and
  `noNestedUserns` children, `execClient`'s waiter and frame copier, `execMain`'s `forward`. These need
  `fork()` to give a working copy of the Blood runtime (allocator, no background threads) and a raw
  `_exit`/`exit_group` that runs no destructors or `defer`s. `pub fn main() -> u8` being the exit status
  does not cover this; an FFI `_exit` is needed (present as `exit_now` in the sys probes).
- **Atomics on shared memory**: `@atomicLoad/@atomicStore(.acquire/.release)` on `Shared.fg` and
  `Shared.blind_n`.
- **std pieces used** (complete list): `std.mem` `eql, startsWith, endsWith, indexOf, indexOfScalar,
  indexOfScalarPos, indexOfAny, indexOfNone, lastIndexOfScalar, splitScalar (with .next/.peek), trim,
  trimStart, trimEnd, sliceTo, span, copyForwards, asBytes, sliceAsBytes, readInt(little), zeroes`;
  `std.fmt` `bufPrint, bufPrintZ, parseInt` (base 10, and base 8 in `unescape`), format specs `{s} {d} {x}
  {o:0>4} {f}` (custom formatter `Typed`); `std.ascii` `isAlphanumeric, isAlphabetic,
  indexOfIgnoreCase, endsWithIgnoreCase`; `std.fs.path` `dirname, basename`; `std.hash.Wyhash`;
  `std.Io.Writer.fixed` (+ `print, writeAll, writeByte, buffered(), .end, .buffer`); `std.math`
  `clamp, maxInt`; `std.meta.eql` (optional `[2]u64` compare); `std.heap.page_allocator.dupe` (twice, for a
  changed link's text: leaks by design); `std.time.ns_per_ms`; `std.elf.EM`; `std.Target.Cpu.Arch`;
  `std.testing`. No `std.json`, `std.crypto`, `std.unicode`, `std.sort` in sandbox.zig.
  `splitScalar` yields empty fields (e.g. `"a::b"` gives `a`, ``, `b`; `""` gives one empty field);
  Blood's `s.split(str)` behaviour on empties is UNVERIFIED, test it before relying on it.
- **Paths are bytes, not UTF-8.** Every path, link text and environment value is `[]const u8` and may be
  invalid UTF-8. Blood's `str` slicing "traps utf8_boundary" and `from_utf8` fails on malformed input.
  Byte-indexed prefix tests (`under`) on a `str` are only safe if slicing at `dir.len()` cannot trap:
  **use `Vec<u8>`/`[u8]` views for paths** (or the byte-string type the core cluster settles on; awl-core.md
  section 19 item 1 lists this as a cross-cluster decision).

### 1.13 Tests (17 `test` blocks)

1. `ubuntuHint` (1771): 4 assertions.
2. "write rule and path normalization" (3761): about 60 assertions on `normalize`, `writable`,
   `guardedPath`, `hidden`, `exposed`, `hideSecret` over fake homes `/home/u`, `/`, with
   `testHome(home, root, env)` (sets globals, replaces `sys.envp`, runs `findMounts`). Works on paths that
   do not exist (so `resolve` falls back to `normalize`). tests/claims.txt quotes three literal lines of
   this test (section 3.6).
3. "the home folder is an allowlist" (3850).
4. "AWL_SANDBOX=docker mounts what bubblewrap would" (3866): makes a tree under the cwd, runs
   `options()` and `docker.translate()`.
5. "a git setting is written so that git reads the same value" (3930).
6. "WSL masks hide Windows from read and from PATH" (3936) (also `envp` PATH rewriting).
7. "one WSL mask per tree" (3963).
8. "the filter denies ..." (3973): BPF interpreter, both architectures.
9. "environment allowlist" (4030): 11 assertions.
10. "a path in the kernel's table of mounts" (4044): `unescape`.
11. "symlinks resolve before the rule" (4049): real symlinks under `/tmp`.
12. "the walk to a settings file" (4072): hard links and symlinks in a temp dir; skipped under `/tmp`.
13. "a folder of nothing but sockets" (4120): binds AF_UNIX sockets.
14. "a socket the kernel lists outside /tmp and /run" (4156): `maskListed`, `maskTerms`, `terms`,
    `docker.translate`.
15. "where the terminals' control sockets are" (4228): `termAt`.
16. "/undo's git has no network" (4250): **starts real bwrap sandboxes** (`setup`, `gitReady`, `execGit`,
    `stop`), skipped when `!on`.
17. "AWL_SANDBOX_HIDE: relative to the project ..." (4298): `findHidden` accept/refuse table.

Test conventions to carry over: tests mutate module state and restore it with `defer`; several return
`error.SkipZigTest` depending on the cwd; Blood's test runner rules differ (a test title equal to a
function name is a duplicate definition, per awl-net.md 12.1; `blood test` wants `*_tests.blood` siblings).
Tests 11 to 17 fork and touch the real filesystem; whether `blood test` (which has a VM engine and a
native engine, `--engine vm|native`) can run FFI/fork tests is UNVERIFIED: assume `--engine native`.

### 1.14 Size and risk

About 3050 lines of code + 600 of tests + 700 of comments. Path policy and argv building (about 1900
lines) are mechanical but unforgiving: one swapped clause is a sandbox escape, and only the shell suite
(tests/sandbox.sh, 154 `ok` sites, 264 checks at run time) catches it. Process plumbing (about 900 lines)
depends on FFI facilities not yet shown to work in Blood (section 6). **Risk: highest of the project.**
Estimated Blood size 3500 to 4500 lines plus the FFI binding. A reasonable first milestone is the pure
part (1.5 "String rules" through "Home allowlist", `normalize`, `resolve`, `writable`, `hidden`,
`guardedPath`, `envOk`, the seccomp table and `gitSetting`) with unit tests 1 to 3, 5 to 10, 15, which
need only `statx`, `open(O_PATH)`, `readlink`.

---

## 2. docker.zig

### 2.1 Purpose

The Docker backend (`AWL_SANDBOX=docker`) for hosts where bubblewrap cannot start but the user may run
containers. One container per session with the mounts `sandbox.options()` chose, translated to Docker's
`--mount`/`--tmpfs`. awl mounts a copy of its own executable read-only at `/.awl/awl` and uses it as the
container's entrypoint (`sandbox-hold`) and as the runner of every command (`sandbox-exec`): the same
seccomp filter, the command's own process group, its pid for `kill -- -PID`, and the group killed when
awl's waiter goes. Only a local `unix://` endpoint, pinned at start; the image pinned to its ID; awl
never pulls.

### 2.2 Imports

`std`, `std.os.linux`, `sys` (`getenv, exists, open, close, read, readFile, writeAll, z, check, envp,
unblockAll, drainSignals`), `sandbox` (`Args`, `writable`, `restrict`; tests: `enforce`), and lazily
`session.mkdirs`.

### 2.3 State

| Name | Role |
|---|---|
| `pub const self_at = "/.awl/awl"` | where awl is inside the container (tests/docker.sh greps it 6 times) |
| `pub var cli: [:0]const u8 = ""` | the docker CLI: first existing of `/usr/bin/docker`, `/usr/local/bin/docker`, `/bin/docker` |
| `pub const Config {image = "ubuntu:24.04", memory_mb: u32 = 4096, cpus = "", pids: u32 = 1024, file_mb: u32 = 1024, tmp_mb: u32 = 0}`, `pub var config` | settings |
| `prepared: bool` | `prepare` ran successfully |
| `endpoint_b[512]`, `endpoint` | holds `"DOCKER_HOST=<endpoint>\0"`; `endpoint` is the part after `=` |
| `image_b[80]`, `pub var image_id` | `sha256:<64 hex>` |
| `arch_b[24]`, `pub var image_arch` | Docker's architecture name of the image |
| `no_recursive: bool` | engine major version >= 25: add `bind-recursive=disabled` |
| `priv_b[512]`, `priv` | `<state>/.awl-docker` |
| `config_env[540]` | `"DOCKER_CONFIG=<priv>\0"` |
| `self_b[560]`, `self_copy` | `<priv>/awl-<pid>` |
| statics | `setup.S.err[256]`, `prepare.S.err[1024]` |

### 2.4 Public API

- `pub fn setup() ?[]const u8` (42): read the settings; null or the refusal (awl exits 2). Resets
  `config`, finds `cli`, sets `prepared = false`.
  - `AWL_SANDBOX_IMAGE`: trimmed of spaces/tabs; refused if empty, > 300 bytes, contains space, tab, CR,
    LF or NUL, or starts with `-`: `"AWL_SANDBOX_IMAGE must be one image name, ID or name@sha256:digest"`.
  - `AWL_SANDBOX_MEMORY` (min 6, "MiB"), `AWL_SANDBOX_PIDS` (min 16, "processes"),
    `AWL_SANDBOX_FILE_SIZE` (min 1, "MiB"), `AWL_SANDBOX_TMP` (min 1, "MiB"): decimal u32 after trimming;
    unparsable counts as 0; out of `[min, 1048576]` -> `"{NAME} must be a whole number of {unit} from {min}
    to 1048576"` (e2e.sh and embed.sh each grep `must be a whole number` once).
  - `AWL_SANDBOX_CPUS`: 1 to 8 chars of `0-9.`, `cpusOk` (at most one dot, at most two decimals, whole part
    <= 1024, value in [0.01, 1024]; `.5` is accepted): else `"AWL_SANDBOX_CPUS must be a number of CPUs from
    0.01 to 1024 (1.5: one and a half)"`.
- `pub fn prepare(state: []const u8) ?[]const u8` (121): once per awl. Steps: `cli` present; `cli` not
  `sandbox.writable`; endpoint = `$DOCKER_HOST` when set and `$DOCKER_CONTEXT` is not, else `docker context
  inspect --format '{{.Endpoints.docker.Host}}' [ctx]` (run with the user's docker variables), trimmed of
  `" \r\n\""`; must start with `unix:///`, be shorter than 512 and have no CR/LF/NUL; `privateFolder(state)`;
  `docker info --format '{{.OSType}} {{.MemoryLimit}} {{.PidsLimit}} {{.CPUCfsQuota}} {{.ServerVersion}}
  {{range .SecurityOptions}}{{.}} {{end}}'` (tokens split on space/CR/LF: os must be `linux`, memory and
  pids `true`, cfs `true` if cpus set, major version from the text before the first `.` (unparsable = 99),
  security options: `name=seccomp...` without `profile=unconfined` required; `name=rootless` or
  `name=userns` refused); `docker image inspect --format '{{.Os}} {{.Id}} {{.Architecture}}' -- <image>`
  (os `linux`, `validId`, `archRefusal` against `uname -m`). Twelve distinct refusal strings, all starting
  `"the sandbox did not start: "` except the first (`"the docker CLI is not at /usr/bin/docker or
  /usr/local/bin/docker"`); copy them from 126-193.
- `pub fn initPidfd(name) i32` (326): `docker inspect --type container --format '{{.Id}} {{.State.Pid}}'
  -- name`; id must be 64 chars; `pidfd_open(pid)`; `/proc/<pid>/cgroup` must contain the id and
  `pidfd_send_signal(pfd, 0)` must succeed; else -1.
- `pub fn remove(name) void` (429): `docker rm --force -- name`.
- `pub const Holder {pid, in, out}`; `pub fn start(argv) ?Holder` (441): fork; child `setsid`, stdin = pipe
  read end, stdout/stderr = pipe write end, `drainSignals`, `unblockAll`, `execve(cli, argv,
  clientEnv(false))`.
- `pub fn newName(buf) []const u8` (472): `"awl-{pid}-{hex of 4 random bytes as little-endian u32}"`.
- `pub const Mnt {tmpfs: bool, src = "", dst, ro = false, mode = "", size_mb: u32 = 0, keep = true}`;
  `pub const Mounts {v: [1024]Mnt, n, overflow; find(dst) ?*Mnt; put(m)}`: `put` first **removes every
  entry whose dst is under the new dst** (the new mount hides them), then appends.
- `pub fn translate(src: []const ?[*:0]const u8, out: *Mounts, data: []const u8) void` (534): bwrap argv
  -> mounts. `--ro-bind`/`--bind S D`: skipped when `D` is `/`, or under `/proc`, `/dev`, `/sys`
  (`private`); `/tmp /tmp` with `tmp_mb > 0` becomes a tmpfs `/tmp` mode `1777` of that size. `--tmpfs D`:
  mode from a preceding `--perms` else `0755`. `--remount-ro D`: `find(D).ro = true`. `--ro-bind-data FD
  D`: copy the fd's contents (at most 16384 bytes) to the file `data` (unlink first, create
  `O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC 0600`) and bind it read-only. `--seccomp`, `--info-fd`,
  `--dev`, `--proc`: skip one argument. `--`: stop. Then the pruning pass: a mask (tmpfs or source
  `/dev/null`) other than `/tmp` is kept only if some **non-mask** mount `b` with another dst has `m.dst`
  under `b.dst`, or (for a tmpfs) `b.dst` under `m.dst`.
- `pub fn runArgv(a: *sandbox.Args, mounts, name, with_net, workdir) ?[]const u8` (672): the `docker run`
  argv, in order: `<cli> run -i --rm --pull=never --init --log-driver=none --name <name>`
  `--network=bridge|none` `--read-only --cap-drop=ALL --security-opt=no-new-privileges --ipc=private
  --shm-size=64m` `--memory <N>m --memory-swap <N>m` [`--cpus <c>`] `--pids-limit <n>` `--ulimit
  fsize=<bytes>:<bytes>` `--user <uid>:<gid>` [`--workdir <root>`] then per mount `--tmpfs <tmpfsArg>` or
  `--mount <mountArg>`, then `--mount type=bind,source=<self_copy>,target=/.awl/awl,readonly,...`
  `--entrypoint /.awl/awl <image_id> sandbox-hold`. Refusals: a CR/LF in any mount path (`"the sandbox did
  not start: a path it would show or hide has a line break in its name (Docker cannot mount it); rename
  it"`), the copy gone (`"...awl's copy of itself for Docker (in .awl-docker in its state folder) is gone;
  restart awl"`).
- `pub fn execClient(argv, env, cwd, pid_fd, name, keep) noreturn` (730): 2.6.
- `pub fn holdMain() u8` (842): `awl sandbox-hold`.
- `pub fn execMain(args: []const [*:0]const u8, envp) u8` (932): `awl sandbox-exec FLAGS -- argv...`.

main.zig dispatches (165-166): `argv[1] == "sandbox-hold"` -> `holdMain()`; `"sandbox-exec"` ->
`execMain(argv[2..], environ)`. These two run **before** any other start-up work.

### 2.5 Private helpers

- Settings: `cpusOk` (81), `validId` (203: length 71, `sha256:` + lowercase hex), `dockerArch` (210:
  `x86_64 -> amd64`, `aarch64 -> arm64`, else unchanged), `archRefusal(buf, image, arch, machine, emulate)`
  (220; exact text in the unit test at 1170).
- Private folder: `privateFolder(state)` (229: mkdirs; open `O_DIRECTORY|O_NOFOLLOW`; must be the user's
  and not group/other writable; `config.json` = `{}\n` mode 0600; `DOCKER_CONFIG=`; `pruneCopies`; copy
  `/proc/self/exe` to `awl-<pid>` mode 0500), `writeNew` (254) and `copyFd` (272) (both: temp file
  `.tmp-<pid>`, `O_EXCL|O_NOFOLLOW`, rename over the target), `pruneCopies` (302: remove `awl-N` and
  `.tmp-N` whose `/proc/N` is gone).
- Running the CLI: `clientEnv(buf, user_ctx)` (353: only `HOME` from the user's environment, plus
  `DOCKER_CONFIG, DOCKER_HOST, DOCKER_CONTEXT, DOCKER_CERT_PATH, DOCKER_TLS_VERIFY` when `user_ctx`; then
  `PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`; then, when not `user_ctx`, the pinned
  `DOCKER_HOST=` and `DOCKER_CONFIG=`), `run(argv, user_ctx, out) ?[]const u8` (385: fork, `setsid`,
  stdout to a pipe, 30 s limit in 100 ms polls, output past `out.len` read and dropped, null unless exit
  status 0).
- Mount text: `private` (519), `under` (524, see 1.5), `docker_tmp_mb` (597), `copyData` (601),
  `tmpfsArg(buf, m)` (623: `"{dst}:{ro,}exec,mode={mode}"` + `",uid={uid},gid={gid}"` unless mode is `1777`
  + `",size={n}m"`; null when dst contains `:` or `,`), `mountArg(buf, m)` (636: `type=tmpfs|bind`
  [`,source=`] `,target=` [`,readonly`] then tmpfs: `,tmpfs-mode={mode}` [`,tmpfs-size={bytes}`]; bind:
  `,bind-propagation=rprivate` [`,bind-recursive=disabled`]), `field(w, key, value)` (653: CSV quoting:
  when the value has `,`, `"`, CR or LF the whole `key=value` is wrapped in `"` with inner `"` doubled).
  Five exact strings are in the unit test at 1086-1099.
- Environment: `envFile(env) i32` (708: a memfd without CLOEXEC, one `NAME=value\n` per variable, skipping
  those with an empty name, over 60000 bytes, CR/LF, a leading `#`, space/tab in the name, or invalid
  UTF-8 (`std.unicode.utf8ValidateSlice`; Blood: `std.bytes.validate_utf8`)).
- Inside the container: `forward(out_fd) noreturn` (857), `readFull` (1039, unused), `blockPipe` (1049:
  block SIGPIPE), `code(st)` (1055), `fail(msg) noreturn` (831: `"awl: {msg}\n"`, exit 126).

### 2.6 The exec protocol (host side `execClient`, container side `execMain` + `forward`)

Host, in the forked child of tools.zig:
1. `efd = envFile(env)`; `devnull_in` = stdin is the character device 1:3; `framed = !devnull_in`.
2. `life` pipe (no CLOEXEC); `outp` pipe only when `pid_fd >= 0`.
3. argv: `<cli> exec -i --env-file /proc/self/fd/<efd> --workdir <cwd> <name> /.awl/awl sandbox-exec
   <flags> -- <argv...>` with flags `lfp`, `lf`, `lp` or `l`.
4. fork; child: stdin = `life[0]`, stdout = `outp[1]` if any, close the rest, `execve(cli, .., clientEnv)`.
5. The waiter closes every fd 0..1023 except stdout(1), `life[1]`, `outp[0]`, `pid_fd`, `keep`, and stdin
   when framed; then `close_range(1024, max)`.
6. framed: fork a copier (`PR_SET_PDEATHSIG`; exits if already orphaned; SIGPIPE blocked) that reads
   stdin in chunks up to 65532 bytes and writes frames to `life[1]`: `u32 little-endian length`, then the
   bytes; a zero-length frame ends the input; then it closes stdin and sleeps forever (keeping the
   lifeline open until the waiter dies). The waiter closes its `life[1]` and stdin.
7. With `outp`: the first line of the exec's stdout is the command's pid in the container, written to
   `pid_fd` (then closed); the rest is passed to stdout. If 32 bytes arrive without a newline, everything
   is passed on and `pid_fd` closed.
8. `wait4`; exit with the status (or `128 + signal`).

Container, `execMain(args, envp)`: usage error (exit 2, `"usage: awl sandbox-exec FLAGS -- COMMAND...\n"`)
unless `args.len >= 3 and args[1] == "--"`. `PR_SET_DUMPABLE 0`; `sandbox.restrict()` (exit 126 on
failure). `p`: a sync pipe so the pid line is printed before the command starts. `f` (with `l`): a
`forward` child turns frames on stdin into the command's stdin through a pipe, buffering up to 256 MiB
(`mmap` with `MAP_NORESERVE`) so that it never stops reading stdin (Docker delivers stdin's EOF, the
lifeline, only after the data before it); a frame length of 0 or > 65536 ends the input. The command:
`setpgid(0,0)`, `PR_SET_PDEATHSIG`, stdin = the data pipe (framed) or `/dev/null` (`l` only), `execve`;
failure prints `"awl: {name, first 400 bytes}: not found in the sandbox image\n"` and exits 127. With `l`:
poll the lifeline (stdin, or the `done` pipe that closes when `forward` exits) and a pidfd of the child;
when the lifeline closes: `SIGTERM` to the group and the child, wait up to 500 ms, `SIGKILL`. Exit code =
the command's.

`holdMain`: `PR_SET_DUMPABLE 0`, `restrict()` (126), write `ready\n` to stdout (failure: 1), then read
stdin until EOF (retry on EINTR), return 0.

### 2.7 Zig techniques

- `inline for (nums) |n|` over a tuple of `{name, ?value, *u32, min, unit}` (53-64): in Blood a small
  function called four times.
- Struct default field values and anonymous struct literals (`.{ .tmpfs = true, .dst = "/tmp", ... }`).
- `[N:null]?[*:0]const u8` argv literals; pointers into module buffers used as environment entries
  (`@ptrCast(&endpoint_b)`).
- A raw `[*]u8` queue over a 256 MiB `mmap` in `forward` (head/tail indices): in Blood a `Vec<u8>` with a
  cap, or the same mmap through FFI.
- `linux.O` packed struct bit-cast to u32 for `fcntl(F_SETFL, O_WRONLY|O_NONBLOCK)`.
- `std.mem.tokenizeAny(u8, out, " \r\n")` (skips empty tokens, unlike `splitScalar`).
- `std.mem.readInt/writeInt(u32, .little)`.
- std list: `mem.trim, indexOfAny, indexOfNone, indexOfScalar, indexOfScalarPos, startsWith, eql, span,
  sliceTo, tokenizeAny, readInt, writeInt`; `fmt.bufPrint, bufPrintZ, parseInt`; `ascii.isDigit`;
  `unicode.utf8ValidateSlice`; `Io.Writer.fixed`; `Io.Dir.cwd().deleteTree` (test only).

### 2.8 Tests (5)

1. "bubblewrap's mounts become Docker's: deeper wins, masks only over the host's" (1061): a 48-word argv,
   the expected 7 mounts in order, 5 exact `mountArg`/`tmpfsArg` strings, the AWL_SANDBOX_TMP variant.
2. "a folder hidden after its files were pinned is empty" (1103).
3. "settings" (1118): 13 environments accepted/refused; `validId`.
4. "an image of another architecture is refused, naming both" (1150): 12 cases and the exact message.
5. "prepare refuses the other architecture's image" (1175): a fake docker CLI as a shell script in a
   memfd, run as `/proc/self/fd/N`; makes a state folder under `/tmp` holding a copy of the test binary.

tests/claims.txt quotes four pieces of this file's text, among them the literal source line
`.{ .image = "386", .host = "x86_64", .ok = true }` and the comment words `tmux's socket folder must be`.

### 2.9 Size and risk

About 950 lines of code. `setup`, `translate`, `mountArg`, `tmpfsArg`, `archRefusal`, `cpusOk` are pure and
easy (about 350 lines, 4 of the 5 tests). `prepare`/`run`/`start`/`privateFolder` are ordinary fork/exec.
`execClient`/`execMain`/`forward` are a three-process pipe protocol with lifetime guarantees; medium-high
risk. **One hard dependency on the binary itself:** awl bind-mounts its own executable into an arbitrary
image and runs it there. The Zig binary is static with no libc, so it runs in any image (alpine,
distroless, scratch-like). A dynamically linked glibc Blood binary would only run in images that ship a
compatible glibc and loader; tests/docker.sh uses `ubuntu:24.04` so the suite could still pass, but the
feature would silently narrow. A static build (musl) is needed to keep the contract.

---

## 3. The test harness

Baseline of the reference binary in this container (root, no hyperfine, no `fd`, no `ip`), from
`/tmp/claude-0/s/888852506525/scratchpad/base/`:

- `unit.log`: `zig build test`: 374 of 375 passed; the failure is `undo.test.X4: a file a command made
  unreadable is left alone and named` (root reads unreadable files). About 1 minute including the build.
- `sandbox.log`: `sandbox: 264 passed, 1 failed, 1 skipped`, rc 1, about 6 minutes of wall time here
  (docs/development.md says 6 s for the suite on the author's machine, which does not match). The failure is
  `probe tools present: install them` (`MISSING-ip`, `MISSING-/usr/bin/fd`); the skip is `runuser/dbus
  probes: no /run/user/0/bus and it cannot be made`.
- `e2e.log`: `e2e: 377 passed, 9 failed, 1 skipped`, rc 1. Failures: `prompt files planted`, `linked
  prompt files`, `ctrl-c in tool: rc=130 1762 ms` (timing), `read-only sessions folder`, `resume a
  read-only session`, `read on a PDF`, `mcp links`, `settings: read-only home`, and the ninth is the TUI part as a whole
  (`FAIL tui:`), inside which 6 screen checks failed (file picker x2, `picking a session resumes it`,
  `held /command` x2, `live reasoning` timing x2 lines). Most are root-ignores-permissions, missing
  tools or timing on a loaded machine. The skip: `host-name
  URL` (no `awl-e2e.test` in /etc/hosts). **A Blood build should be compared against this baseline, not
  against zero failures.**

### 3.1 How each suite is invoked

| Suite | Invocation against a binary | Time (docs / here) | Needs |
|---|---|---|---|
| `tests/check.sh` | `sh tests/check.sh PATH` (cwd = repo root: it runs `tests/peak.sh`) | 1 s / n.a. | `file`, `readelf`, `python3`, `hyperfine` (skipped without, fails under `CI=true`) |
| `tests/peak.sh` | `tests/peak.sh PATH` prints one number (KB) | few s | python3 |
| `tests/e2e.sh` | `bash tests/e2e.sh PATH [core|tui1|tui2]` | 141 s with embed / > 6 min here | python3, openssl, git, rg, bwrap; reads `build.zig.zon`; writes `.zig-cache/` |
| `tests/tui.py` | `python3 tests/tui.py PATH` (or `tests/tui_part.py PATH tui1|tui2|all`) | 57 s | pty; reads `../build.zig.zon` for the version |
| `tests/typing_lag.py` | `python3 tests/typing_lag.py PATH --keys 30 --check` | s | |
| `tests/embed.sh` | `bash tests/embed.sh PATH` | 68 s | reads `build.zig.zon` |
| `tests/sandbox.sh` | `bash tests/sandbox.sh PATH` | 6 s (docs) / 6 min here | `/usr/bin/bwrap` (hard fail without), git, python3, curl, ip, unshare, busctl, find, `/usr/bin/rg`, `/usr/bin/fd`, tmux, cargo/npm/go/zig for toolchain checks |
| `tests/nosandbox.sh` | `bash tests/nosandbox.sh PATH [off blocked missing]` | s | `unshare -Ur` for `blocked` |
| `tests/docker.sh` | `bash tests/docker.sh PATH` | CI only | Docker engine + image `ubuntu:24.04` |
| `tests/wsl.sh` | by hand on WSL | | |
| `tests/lint.sh` | `sh tests/lint.sh [zig]` (no binary) | 2 s | zig, shellcheck, ruff, actionlint, git history |
| `tests/verify.sh` | `tests/verify.sh [--all]`: drives `zig build lint/test/check/e2e/sandbox` | 4 min | zig |
| `tests/turns.sh` | `tests/turns.sh PATH N CMD` (benchmark, prints ms/turn) | | |
| `arena/test_proxy.py` | `python3 arena/test_proxy.py PATH` | 3 s | |

All suites take the binary as `$1` and resolve it with `realpath`; none requires the file to be named
`awl` or to live in `zig-out/`. The default path `zig-out/bin/awl` is only a default. They share
`tests/lib.sh` (`serve`/`stop`/`keep` for `tests/fake_sse.py`, a fake `notify-send` through
`AWL_TOOL_DIR`, and the `saved`/`relinked`/`kept` scenario helpers used by sandbox.sh) and
`tests/fake_sse.py` (a scripted OpenAI-compatible SSE server; prints its port; logs each request as a
JSON line). Result lines are `ok   name` / `FAIL name: detail` / `skip name`; each suite ends
`<suite>: N passed, M failed[, K skipped]` and exits non-zero if any failed; under `CI=true` a skip is a
failure.

### 3.2 `tests/check.sh`: properties of the binary

| Check | Assertion | Blood build |
|---|---|---|
| static | `file B | grep 'statically linked'` | **fails** for the default build (observed: dynamically linked PIE needing `libc.so.6`); a musl static build exists in another agent's probes (`probes/blood-lang/p1musl`: `statically linked`) |
| no unwind tables | (stripped binaries only) `readelf -lW` shows no `GNU_EH_FRAME` program header | **fails** as built (the spike binary has `PT_GNU_EH_FRAME`); needs `-fno-asynchronous-unwind-tables`/a linker flag or a strip step, UNVERIFIED |
| `.debug` twin, build-id | only for files named `awl-linux-*`: `B.debug` exists, `B` is its first bytes except the section-header fields, `.debug_frame` and `.symtab` present, the GNU build-id equals the first 16 bytes of SHA-256 of `B` with the id zeroed | Zig-specific pipeline (`scripts/strip.zig`); needs a rewrite of the release step or dropping the check |
| panic line | run `B -p hi` under `ulimit -v <loadable segments + 512 KB>`: exit code **134** and stderr exactly `awl: panic: mmap` | depends on awl reserving its arena with one `mmap` at start and a custom panic handler; a libc/Blood runtime under that limit will most likely fail earlier and differently (loader errors, exit 127, or a runtime abort message). Needs redesign of the check (e.g. a hidden flag that triggers a panic) and a Blood panic hook that prints one line and exits 134 (`abort()` gives 134 = 128 + SIGABRT, but with a core dump unless `ulimit -c 0`) |
| idle RSS | `B --idle-rss` prints a number (KB); reported only (reference: 1156) | needs the flag |
| startup | `hyperfine -N -w 20 -r 200 "B --version"` mean <= **3 ms**; `B --idle-rss` in an empty HOME <= **5 ms** | plausible: the dynamically linked spike binary runs in about 2 ms wall under `time` here (not a hyperfine measurement) |
| peak RSS | `tests/peak.sh B` <= **8192 KB**: a 50-turn scripted session; awl prints `peak_rss_kb N` on stderr when `AWL_RSS=1` | needs the `AWL_RSS` probe; glibc + allocator overhead makes 8 MB tight, UNVERIFIED |
| size | printed, not gated (reference 1,320,696 bytes) | |

### 3.3 What the other suites assume about the binary

- **`--version`** (embed.sh): exactly one line `awl <version> (<7 hex>|unknown)` on stdout, nothing on
  stderr, exit 0; the version is read from `build.zig.zon` with
  `sed -n 's/^ *\.version = "\(.*\)",$/\1/p'`. tui.py reads the same file with a regex. A Blood rewrite
  that drops `build.zig.zon` breaks both until they read `package.blood` (or the file is kept as the
  version source). A renamed program changes the `awl ` prefix here and in about 1000 other test strings.
- **The process title**: e2e.sh ("its command line shows no prompt, so pkill -f with a word of the task
  leaves it running") reads `/proc/$PPID/cmdline` of awl: awl scrubs its own argv in place. Needs write
  access to the argv memory (main.zig; in Blood through FFI only, UNVERIFIED).
- **Forks keep the command line**: sandbox.sh line 586 finds the watcher as a child of awl whose
  `/proc/PID/cmdline` first word equals `$AWL`, and bounds its CPU time; so the watcher must be a fork of
  awl, not an exec of another program.
- **File descriptors**: sandbox.sh 1615-1654 starts awl with 90 to 110 inherited descriptors and with
  `ulimit -n` 32 to 1024, and expects every sandbox to start with the git settings and the seccomp
  filter. The code keeps its fds for bwrap above 2 (`aboveStdio`) and the watcher uses fds 3 and 4 after
  `close_range(5, ..)`. A runtime that opens descriptors of its own at fixed numbers would collide
  (none seen in the spike's strace).
- **Inside the sandbox** (sandbox.sh 118-120): `NoNewPrivs: 1`, `CapEff` and `CapBnd` all zero, keyring
  syscalls return EPERM, and `Seccomp: 2` for pids 1 and 2 (the holder's `sh`/`sleep` got the filter
  from `bwrap --seccomp`).
- **`/tmp/awl-<pid>-*.log`** names, `.awl-<pid>-<name>` scratch files, `*.awl-refused` names,
  `awl-sandbox` cache folder, `.awl-docker`, container names `awl-<pid>-<hex>`, `/.awl/awl`: all contain
  the program's name and are checked by the suites.
- **Exit codes**: 2 for a refused start (`stopped` in nosandbox.sh), 126/127/`128+n` from the sandbox
  runner, 130 on Ctrl-C (e2e), 134 on panic.
- **Scratch folder name**: e2e.sh, sandbox.sh, nosandbox.sh, docker.sh create their work folders under
  `<repo>/.zig-cache/` (not `/tmp`, which commands may write). Only a name, but `.gitignore` and
  verify.sh (`.zig-cache/atif-e2e-session.jsonl`) know it.
- **Timing**: several e2e/tui checks time Ctrl-C and startup ("fail on a loaded machine").
- `tests/sandbox.sh` copies `tests/sandbox_abi.py` (30 lines: the 32-bit and x32 keyring probe) into the
  project and runs it inside the sandbox.
- `tests/nosandbox.sh` greps: `stopped before its first request: .*<why>.*AWL_SANDBOX=off in a throwaway
  container.*AWL_SANDBOX=docker.*AWL_SANDBOX=on` (main.zig's line around `unusable()`), `not run: the
  sandbox did not start`, `not run: awl runs the model.s commands in a bubblewrap sandbox and
  /usr/bin/bwrap is missing` (tools.zig), `the model.s commands are refused`, `is hidden by
  AWL_SANDBOX_HIDE`, `1→needle here` (read's line format).

### 3.4 `build.zig` steps and what replaces them

| Step | What it does | Blood equivalent |
|---|---|---|
| default install | `src/main.zig`, ReleaseSmall, `strip`, no unwind tables, `single_threaded`, `link_libc = false`; build options `version` (from `build.zig.zon`), `commit` (`-Dcommit` or `git rev-parse HEAD` at the top level, else `unknown`), `no_skills`, `no_todo` | `blood build -o BIN`; a build-time constant mechanism for version/commit is UNVERIFIED (awl-core.md lists it as a cross-cluster probe) |
| `release` | both arches, baseline CPU, zero build-id, `scripts/strip.zig` cuts `awl-linux-<arch>` and writes `.debug` | `blood build --target TRIPLE`; cross builds and reproducibility UNVERIFIED |
| `test` | Debug unit tests of every file imported in main.zig's test block | `blood test` |
| `lint` | `sh tests/lint.sh <zig>` | rewrite (3.6) |
| `check` | `sh tests/check.sh <exe>` | as is, minus what 3.2 says |
| `e2e` | `timeout 20m bash tests/e2e.sh <exe>` then `timeout 20m bash tests/embed.sh <exe>` | a Makefile or script |
| `sandbox` | `timeout 20m bash tests/sandbox.sh <exe>` then `timeout 5m bash tests/nosandbox.sh <exe>` | same |

### 3.5 CI and release

`.github/workflows/ci.yml` (348 lines) jobs: `lint` (`zig build lint`, full history); `suite` (matrix os x
part `core|tui1|tui2`: mise installs zig + hyperfine, removes Ubuntu's `bwrap-userns-restrict` AppArmor
profile, adds `127.0.0.1 awl-e2e.test` to /etc/hosts, `zig build -Doptimize=ReleaseSmall`, `zig build
test`, `zig build check`, `bash tests/e2e.sh zig-out/bin/awl <part>`, `tests/embed.sh`,
`tests/push_check_test.sh`, arena tests); `test` (gate over `suite`); `sandbox` (`zig build sandbox`, then
`tests/docker.sh`); `ubuntu` (AppArmor on: `nosandbox.sh blocked`, then docs/ubuntu.md's steps, then the
suites); `release` (`zig build release` and all suites on `zig-out/release/awl-linux-$(uname -m)`);
`ubuntu26`; `platforms` (containers: unprivileged, without bwrap, privileged as root); `arch` (Arch
Linux); `binaries` (artifact upload). Runners: `ubuntu-24.04` and `ubuntu-24.04-arm`.

`.github/workflows/release.yml` (151 lines): `gate` (tag matches `build.zig.zon`, commit on main, CI jobs
green by name), `build` on two runners (`scripts/release.sh`, unit tests, all suites, `sh tests/check.sh
$rel`), `publish` (the four builds must be byte-identical: `cmp` of `SHA256SUMS`; attestation; `gh release
create` with `awl-linux-x86_64`, `awl-linux-aarch64`, `SHA256SUMS`, the `.debug` files, LICENSE).

`scripts/release.sh`: pins Zig 0.16.0 by sha256 from ziglang.org, `zig build release`, writes
`SHA256SUMS`. `scripts/strip.zig` (77 lines): ELF64-LE surgery (cut after the last `PT_LOAD`, zero
`e_shoff/e_shnum/e_shstrndx`, write a 16-byte GNU build-id = SHA-256 prefix of the cut file). It is a
host tool, not part of awl; it could stay in Zig, be rewritten in Python (check.sh already carries the
verifying half in Python), or go with the check.

`docs/releasing.md` promises: static, no libc, the same bytes from any host for a given source and
compiler version, a `.debug` twin, the three asset names and the `sha256sum` format "stay as they are".
`docs/development.md` documents `mise install`, `zig build *`, the table of suites, the CI parts, and
"Small and light".

### 3.6 `tests/lint.sh` rules, one by one

| Rule | Reads | In a Blood rewrite |
|---|---|---|
| `zig fmt --check src build.zig build.zig.zon` | Zig sources | replace with `blood lint`/format check |
| no `== {}` in `src/*.zig` | Zig-specific bug class | drop |
| every file with `test "` is imported in main.zig's test block | Zig-specific | drop (Blood finds `*_tests.blood`) |
| Zig version equal in mise.toml, build.zig.zon, scripts/release.sh, release.yml | | replace with the Blood toolchain pin |
| fake server only through tests/lib.sh; no `$RANDOM` | tests/*.sh | keep |
| budget line stripped only by tests/budget.py | tests | keep |
| "std lib only, no libc": no `.dependencies` in build.zig.zon, no `link_libc = true` etc. in build.zig | | **cannot hold** (Blood links libc; pkgs are dependencies); drop or restate |
| no tracked secrets / credential-shaped strings | git | keep |
| tests/textlint.py (AGENTS.md size, paths and settings named in docs exist) + its self-test | docs | keep; paths change |
| tests/parts_test.sh (every e2e check in a CI part; expects the strings `zig build test`, `zig build check`, `zig build sandbox` in ci.yml) | ci.yml | edit the expected strings |
| tests/claims.txt: 369 lines `file | text | promise`; the text must occur in the file | 59 lines point into `src/*.zig` (sandbox.zig 11, docker.zig 4, undo 17, tools 11, mcp 9, redact 5, agy 2, agent 1) and quote **Zig test names and literal Zig source lines** | every one of those 59 lines must be rewritten to point at the Blood file and its test title; the other 310 point at test scripts and CI and stay |
| tests/newcode.py: no new comment and no new `catch {}` in `src/` over main | Zig syntax | drop or rewrite |
| docs/safety.md and tests/claims.txt change together | git | keep |
| arena/LOG.md promises older than 14 days | | unrelated |
| tests/attribution.sh (+ self-test): one author, no co-author lines | git | keep (AGENTS.md repeats it) |
| every `AWL_*` read by `getenv("AWL_...")`/`num("AWL_...")` in `src/*.zig` has a row in docs/settings.md and is in `awl -h` (the block `const usage =` ... `;` in src/main.zig) and vice versa | greps Zig syntax | rewrite the two greps for Blood syntax and the new usage constant |
| shellcheck, ruff, actionlint | scripts | keep |
| slash commands: `const commands = [_]Cmd{` table vs `fn command(text: []const u8) ?bool` in src/tui.zig | regex over Zig | rewrite for the Blood file |
| every `test "..." { ... }` in `src/*.zig` contains `expect` | regex over Zig | rewrite (`assert`) |
| high-risk files (`src/sandbox.zig`, `redact.zig`, `auth.zig`, `tls.zig`) change only with a test (`+test "` or `expect` in the diff, or a change to their suite) | git diff | rename the paths |
| tests/lint_test.sh plants one mistake per rule (edits `src/jint.zig`, `src/sandbox.zig`) | | rewrite with lint.sh |

For the two modules of this document, the lint rule on `getenv("AWL_...")` covers these names read here:
`AWL_SANDBOX, AWL_NETWORK, AWL_SANDBOX_NET, AWL_SANDBOX_SOCKETS, AWL_SANDBOX_HIDE, AWL_SANDBOX_WRITE,
AWL_SANDBOX_HOME, AWL_SANDBOX_IMAGE, AWL_SANDBOX_MEMORY, AWL_SANDBOX_PIDS, AWL_SANDBOX_FILE_SIZE,
AWL_SANDBOX_TMP, AWL_SANDBOX_CPUS, AWL_DOCKER_PLATFORM_OK` (and `AWL_MCP`, `AWL_ACCOUNTS` through
`absEnv`, which the grep does not see here but does in mcp.zig/quota.zig).

### 3.7 `tests/claims.txt` lines that quote these two files (must be re-pointed)

- sandbox.zig: the titles of tests 2-like fragments `test "sandbox: the filter denies the key, io_uring and
  vsock calls of every ABI on both architectures, and nothing else"`, `test "sandbox: environment
  allowlist"`, `test "sandbox: WSL masks hide Windows from read and from PATH"`, `test "sandbox: the home
  folder is an allowlist"`, `test "sandbox: /undo's git has no network`, `test "sandbox: the walk to a
  settings file`, `test "sandbox: AWL_SANDBOX=docker mounts what bubblewrap would`, `test "sandbox: a socket
  the kernel lists outside /tmp and /run`; and the literal lines `"/home/u/.cache/zig/p/x/build.zig",
  "/home/u/.cache/pre-commit/x"`, `".config/mise/conf.d/a.toml", ".config/mise.toml"`,
  `guardedPath("/home/u/proj/APPEND_SYSTEM.md") and !guardedPath("/home/u/proj/notes.md")`.
- docker.zig: `test "docker: a folder hidden after its files were pinned is empty`, `test "docker: an image
  of another architecture is refused`, `.{ .image = "386", .host = "x86_64", .ok = true }`, `tmux's socket
  folder must be`.

Simplest path: keep the same test titles in Blood (`test "sandbox: environment allowlist" {`) so only the
file name changes, and reword the three literal-code claims.

---

## 4. Files that reference Zig, the name "awl", or `src/*.zig`

Counted with `git ls-files | xargs grep` (arena/tasks fixtures and src/ excluded).

**Mention Zig (word `zig`, any case), 71 files:**
- Build and release: `build.zig`, `build.zig.zon`, `mise.toml`, `scripts/release.sh`, `scripts/strip.zig`,
  `.github/workflows/ci.yml`, `.github/workflows/release.yml`, `.gitignore`.
- Tests: `tests/check.sh`, `claims.txt`, `docker.sh`, `e2e.sh`, `embed.sh`, `lint.sh`, `lint_test.sh`,
  `newcode.py`, `nosandbox.sh`, `parts_test.sh`, `peak.sh`, `push_check.sh`, `push_check_test.sh`,
  `sandbox.sh`, `screen.sh`, `textlint.py`, `textlint_test.sh`, `tui.py`, `turns.sh`, `verify.sh`,
  `wsl.sh`. In most of these the only mention is the default path `zig-out/bin/awl` and the scratch
  folder `.zig-cache`; in `sandbox.sh` and `e2e.sh` Zig is also a **subject under test** (the sandbox's zig
  cache swap `~/.cache/zig` -> `~/.cache/awl-sandbox/zig`, toolchain builds inside the sandbox): those
  stay, they test awl's handling of other people's Zig projects.
- Docs: `README.md`, `CHANGELOG.md`, `PLAN.md`, `docs/benchmarks.md`, `development.md`, `embedding.md`,
  `log.md`, `nested-sandbox.md`, `releasing.md`, `safety.md`, `using.md`, `wsl.md`.
- Arena (benchmark tooling): 27 files under `arena/`.

**Name `src/*.zig` paths, 31 files:** `build.zig`, `CHANGELOG.md`, `docs/development.md`,
`docs/embedding.md`, `docs/nested-sandbox.md`, `docs/safety.md`, `docs/wsl.md`, `tests/claims.txt` (59
lines), `tests/e2e.sh` (two fake model replies that mention `src/p.zig`, `src/mod_%d.zig`: test data, not
references), `tests/lint.sh`, `tests/lint_test.sh`, `tests/push_check_test.sh`, `tests/textlint.py`,
`tests/textlint_test.sh`, and 14 arena files.

**The word `awl`:** tests 1049 occurrences, src 855, arena 806, docs 577, CHANGELOG 196, README 35,
.github 35, scripts 12, build.zig 9. A rename of the program touches: the binary name and `awl
<version>` line; every `awl: ` stderr prefix (this cluster: 20 sites); the environment prefix `AWL_`
(about 90 settings; embedders' contract in docs/embedding.md); state/config folders
(`~/.config/awl`, `$XDG_STATE_HOME/awl/sessions`); the on-disk names in 3.3; the subcommands
`sandbox-hold`/`sandbox-exec`; release asset names `awl-linux-<arch>`; the GitHub URL in `ubuntuHint`.
**Recommendation for the fork: keep the `awl` program name, `AWL_*` variables and on-disk names inside
the binary while porting (so the suites run unmodified against the Blood build), and rename the
repository/package only.** A later rename is then one mechanical commit across src, tests and docs.

AGENTS.md (project instructions, checked in): run `tests/push_check.sh --install` in a new clone before
the first commit; no co-author / generated-by / session line in any commit; commit or push only when the
user asks. `tests/push_check.sh` runs `zig build lint` and `zig build test` in a bubblewrap clone before
a push: it too is Zig-bound.

---

## 5. Sequence, interfaces, hardest pieces

### 5.1 Dependency-ordered porting sequence

Prerequisites from other clusters: the `sys` binding (fork, execve, pipe2, poll, wait4, statx,
getdents64, readlink, open/openat with flags, dup2, fcntl, prctl, kill, setsid, getrandom, `_exit`),
`sys.configPath/homeConfig/getenv/envp/childEnvp`, `session.dirPath/mkdirs/view_path`, a byte-path type.

1. **`paths`** (leaf, new module): `under`, `inHome`, `absEnv`, `dirname`/`basename` with Zig's edge
   cases, `normalize`, `absolute`, `kindOf`, `fileId`, `readLink`, `fdPath`, `resolve`. Tests: normalize
   cases, "symlinks resolve before the rule", `unescape`.
2. **`seccomp`** (leaf): the table of 1.10 and its interpreter test; `restrict()`.
3. **`sbx_argv`** (leaf): `Args` (`add`, `addAll`, `has`, `bindIf`, `bindAt`, `mask`, `overflow`).
4. **docker, pure half**: `Config`, `setup`, `cpusOk`, `validId`, `dockerArch`, `archRefusal`, `Mnt`,
   `Mounts`, `translate`, `tmpfsArg`, `mountArg`, `field`. Tests 1 to 4 of docker.zig.
5. **sandbox policy state**: the `Sandbox` struct; `findMounts`/`mount`/`mountList`/`plain`; secrets;
   `findWsl`; `writable`, `rawWritable`, `exposed`, `hidden`, `ruleHidden`, `secret`, `inSecrets`,
   `inSessions`, `shown`, `whyHidden`, `guardedAt`, `guardedPath`, `envOk`, `envp`, `linuxPath`; `setup`
   without docker and hide. Tests 2, 3, 6, 7, 9.
6. **AWL_SANDBOX_HIDE**: `findHidden`, `hideEntry`, `walkLinks`, `addHidden`, `linkSig`, `hideProblem(s)`,
   `walkHidden`, `userHidden`, `inHide`, `hideLinks`, `gitKnows`, `hideSum`. Test 17.
7. **Settings locks**: `walkSettings`, `lockAll`, `lockPrompts`, `cannot`, `wayOut`, `Typed`, `addLock`,
   `secondName`, `namedIn`, `common`, `lockedHere`, `plainFile`, `wholeOk`, `wholeDir`, `showConfig`.
   Test 12.
8. **Git folder and guarded bookkeeping**: `gitPointer`, `linkedGit`, `isSubmodule`, `made`, `adopt`,
   `allowGuarded`, `moveAside`, `opRuns` family, `sweepOps`.
9. **bwrap argv**: `options` and all its helpers (sockets, terminals, pins, host caches, `gitIdentity`,
   `gitSetting`). Tests 4, 5, 13, 14, 15.
10. **Start/stop**: `probe`, `unusable`, `build`, `ready`, `stop`, `noNestedUserns`, `pinLinks`, `settle`,
    mount-table tracking, `execIn`, `execOnce`, `gitReady`, `execGit`. Test 16; then
    `tests/nosandbox.sh` and the first third of `tests/sandbox.sh`.
11. **Watcher and sweeps**: `watchHidden` and friends, `Shared` (or its pipe replacement), `sweepGuarded`,
    `foreground`, `watchStopped`, `watchUnsaid`, `blindBy`, `lostAt`. Rest of `tests/sandbox.sh`.
12. **docker, process half**: `privateFolder`, `run`, `prepare`, `start`, `initPidfd`, `remove`, `runArgv`,
    `envFile`, `execClient`, `holdMain`, `execMain`, `forward`, `dockerStart`. docker.zig test 5,
    sandbox.zig test 4, `tests/docker.sh`.

Steps 1 to 9 need no namespaces and can be unit-tested anywhere; 10 to 12 need bwrap / Docker.

### 5.2 Interfaces other clusters need from these modules

From sandbox (callers counted with grep over `src/*.zig`):

- **tools.zig** (the heaviest user): `on` (19 uses), `enforce`, `net` (read and written), `no_net`,
  `missing`, `backend`, `root`, `ended` (read and reset), `changed`, `guarded` (array and its length),
  `absolute`, `resolve`, `fdPath`, `writable`, `hidden`, `whyHidden`, `guardedPath`, `allowGuarded`,
  `userHidden`, `findHidden`, `hideProblem`, `hideLinks`, `unlockable`, `namesLock`, `acting`, `begin`,
  `ready`, `stop`, `foreground`, `sweepGuarded`, `sweepOps`, `watchStopped`, `watchUnsaid`, `lostAt`,
  `blindBy`, `envp`, `execIn`, `execOnce`.
- **mcp.zig**: `enforce` (17), `writable` (9), `resolve`, `exposed`, `hideSecret`, `lockSettings`,
  `lockedHere`, `plainFile`, `showConfig`, `no_net`.
- **undo.zig**: `on`, `enforce`, `root`, `absolute`, `resolve`, `guardedPath`, `userHidden`,
  `findHidden`, `hiddenPaths`, `gitReady`, `execGit`.
- **agent.zig**: `describe`, `on`, `missing`, `net`, `no_net`, `kindOf`, `userHidden`.
- **tui.zig**: `on`, `enforce`, `missing`, `backend`, `hiddenInGit`, `hiddenPaths`, `hideLinks`,
  `hideProblem`, `scratch`, `unlockable`, `userHidden`.
- **main.zig**: `setup` (through agent/quota), `unusable`, `unlockable`; dispatch of `sandbox-hold` /
  `sandbox-exec` to docker before anything else.
- **agy.zig**: `enforce`, `resolve`, `writable`. **quota.zig**: `paths_only` (written), `setup`,
  `exposed`, `plainFile`. **image.zig / llm.zig**: `envp`, `execIn`. **skills.zig / prompts.zig**:
  `showSkill` / path rules.
- Callers of `execIn`/`execOnce`/`execGit` fork first and build `argv`/`env`/`cwd` as NUL-terminated C
  arrays; the Blood signature should take `Vec<str>` (bytes) and do the conversion inside, after the
  fork.
- `sweepGuarded`'s out-parameters are arrays of `guarded.len` names; return a struct of three `Vec<str>`
  and a count instead.
- `sweepOps` takes a callback `fn(path, moved: bool)`; Blood closures "can't live in locals/fields" but can
  be passed as parameters (`(str, bool) -> ()`), or return a `Vec<(str, bool)>`.

From docker: only sandbox and main use it (`setup`, `prepare`, `translate`, `runArgv`, `start`,
`initPidfd`, `remove`, `newName`, `execClient`, `holdMain`, `execMain`, `cli`, `config.image`,
`config.tmp_mb`, `image_arch`, `Mounts`).

What these modules need from others: `sys` (1.2), `session.dirPath/mkdirs/view_path`, `buf.Buf`.

### 5.3 The hardest 10 pieces

1. **Fork-without-exec children that keep running awl's code** (the watcher for the whole session, the
   `execIn` waiter, `execClient`'s waiter and copier, `forward`): correctness of the Blood runtime after
   `fork`, `_exit` without unwinding, and no stray inherited descriptors (the session lock: "a resume
   refused").
2. **`setns(pidfd, NEWUSER|NEWNS|NEWNET|NEWPID)` + fork + seccomp + cap drop + execve** in `execIn`: after
   `setns` the process is in another mount and user namespace; anything the runtime lazily opens after
   that (locale, `/proc`, loader) resolves inside the sandbox. With a static binary and no I/O between
   `setns` and `execve` it is safe.
3. **`options()` ordering**: about 90 lines whose order is the security property, plus `pin`, `pinned`,
   `pinParents`, `pinHidden`, `pinSockets` that re-add binds on top; verified only by tests/sandbox.sh.
4. **`walkSettings` + `lockAll`**: a hand-written path walk that reasons about who could replace each
   component; 11-case unit table, and e2e.sh greps its messages.
5. **The guarded-path state machine** (`absent/had/away/links/quiet/stale`, `adopt`, `sweepGuarded`,
   `build`'s preamble, `cameBack`, `ended`): spread over four functions and two processes.
6. **Mount-table tracking** (`settle`, `mountOf`, `tableSum`, `lost`, `guarding`): parsing
   `/proc/PID/mountinfo` with `POLLPRI` wakeups, in both the parent and the watcher, sharing a file offset
   (hence `pread`).
7. **The watcher's shared state** (`Shared` mmap with atomics) and its exit-code protocol (3/4/5/6),
   including the rate limiter and the "blind" fallbacks for exhausted inotify instances/watches.
8. **Socket discovery** (`scanSockets` with depth/`mine`/`whole` rules, `onlySockets`, `maskListed` over
   `/proc/net/unix` with a streaming line parser, `termAt`/`terms`/`termIn` for tmux and Herdr): many
   special cases, each with a sandbox.sh scenario.
9. **docker's exec protocol**: framed stdin over the lifeline, the pid line, the 256 MiB buffer, the
   TERM-then-KILL of the group, all across `docker exec -i`.
10. **Byte paths in a UTF-8 `str` language**: every rule is a byte-prefix comparison on kernel paths that
    need not be UTF-8; plus NUL-terminated argv/env arrays for `execve` whose backing storage must stay
    alive in the child.

Close runners-up: `resolve()` (`O_PATH` + `/proc/self/fd`), `pinLinks` (`NS_GET_USERNS` ioctl,
`open_tree`, `move_mount` by raw syscall number), `gitIdentity` (memfd handed to bwrap as
`--ro-bind-data`), the AWL_SANDBOX_HIDE link rules (`walkLinks`, `linkSig`, `walkHidden`).

---

## 6. Blockers and open questions

Nothing below was compiled by me; each item says what is known and what is not.

1. **Static binary without libc** (`tests/check.sh` "static"; docs/releasing.md; docker.zig's
   self-mount into arbitrary images). Known: default Blood output is a dynamically linked PIE with
   `PT_GNU_EH_FRAME` (inspected `scratchpad/spike/spike-bin` with `file`, `ldd`, `readelf -lW`); another
   agent produced `probes/blood-lang/p1musl` which `file` reports as `statically linked`. Unknown: whether
   a musl static build works with the FFI surface this module needs, and how to drop unwind tables.
2. **Panic contract** (`awl: panic: mmap`, exit 134, under `ulimit -v`): tied to awl's own arena
   reservation and Zig's panic handler. Not attempted. Expect to redesign the check.
3. **Raw syscalls with no libc wrapper** (`open_tree`, `move_mount`, `pidfd_send_signal`, `seccomp`,
   `close_range` on old glibc/musl, `NS_GET_USERNS` ioctl). Known: `probes/sys/p3` declares variadic
   `syscall` bindings (`fn statx_sys(nr: i64, ...dirfd: i64, ...) = "syscall"`) and `p6` uses a C shim
   (`Link { c_sources: ["shim.c"] }`). Not re-run by me. A C shim contradicts "std lib only" but is the
   low-risk route for seccomp and `sock_fprog`.
4. **`fork()` then long-running Blood code in the child**, and `_exit` semantics. Known: the spike binary
   makes no `clone` call (single-threaded at start); `probes/sys/p3` and `p7` bind `fork` and an exit call (not re-run by me). Unknown:
   allocator and signal-handler behaviour in the child over minutes, `defer` running in a child that
   calls `_exit` (it will not; that is wanted), and whether `blood test` can host such tests.
5. **Shared anonymous memory with atomics** (`Shared`). Not attempted; recommended replacement by pipes
   (0.2) removes the need.
6. **Mutable program-wide state**: refused at top level (VERIFIED by awl-net). `tools.zig` and friends
   reach `sandbox.on`, `sandbox.net`, `sandbox.root` as globals in about 150 places; the state struct
   must be threaded through all of them or provided by a stateful service layer (`blood guide effects`),
   whose cost per access is UNVERIFIED.
7. **Byte-string paths**: `str` is UTF-8 with trapping slices. Unknown which type the project standardises
   on; this module needs prefix tests, `/`-splitting and concatenation on arbitrary bytes.
8. **Reproducible two-architecture release** (byte-identical from x86_64 and arm64 hosts, the
   `.debug` twin and content-derived build-id): `blood build --target TRIPLE` exists per SKILL.md;
   determinism and cross-linking against a C library are UNVERIFIED. Linux arm64 Blood programs "need
   Armv8.2 with dot product; `BLOOD_CPU=generic` drops that" (SKILL.md), which bears on "baseline CPU".
9. **Budgets**: startup <= 3 ms and peak RSS <= 8 MB over the 50-turn session. Only a `time` of the
   hello-world spike was observed (about 2 ms wall). Not measured for anything realistic.
10. **Lint and claims tied to Zig syntax** (3.6, 3.7): not a language blocker, but `zig build lint` is
    part of the pre-push hook and of CI's required checks; 59 claims lines and about 8 lint rules must be
    rewritten before any suite named `lint` can pass.
11. **Environment in this container** (affects baselines, not the port): running as root (permission
    tests fail, `/run/user/0` absent), no `hyperfine` (startup check skipped), no `fd`, no `ip`; Docker
    CLI present at `/usr/bin/docker` but an engine was not checked.
