# awl -> Blood porting specification: agent cluster

Modules covered (all in /home/user/awl/src): `diff.zig` (642 lines), `undo.zig` (1998), `log.zig` (2489),
`session.zig` (1208), `agents.zig` (1413), `tools.zig` (5266), `agent.zig` (3706). Total ~16.7k lines, 171 `test` blocks.

Conventions in this document
- "Buf" is awl's `buf.zig` `Buf`: a fixed-capacity, mmap-reserved byte buffer (`Buf.init(cap)`, `add(bytes)`,
  `byte(c)`, `print(fmt,args)`, `items()`, `len`, `cap`, `truncate(n)`, `reset()`, `extend(n) -> []u8`, `full()`,
  `free()`). Writes past `cap` are silently dropped and `full()` becomes true; MANY call sites depend on that
  "silently truncating, never failing" contract (they test `full()` or compare `len` afterwards). A Blood port
  needs one shared `Buf` type with exactly this behaviour (owned by the cluster that ports buf.zig).
- Nothing in this document was compiled in Blood (the task did not require it): every Blood remark is
  UNVERIFIED design advice derived from `skills/blood/SKILL.md` and `pkg/diff/README.md` only.
- "byte-for-byte" items are strings the shell/python suites in /home/user/awl/tests or the Zig unit tests compare.

---------------------------------------------------------------------------------------------------

## 1. diff.zig (642 lines, 4 tests)

### Purpose
Renders a coloured, line-numbered, syntax-highlighted, word-level diff of two byte strings (old/new file
content) into a `Buf` for the terminal UI and for tool-result previews. It has its own line diff (greedy
"agree" search plus small LCS tables), its own word-pair marking, masking of secret lines (redact), notes for
"invisible" differences (line ends, blanks), and row/column limits. It is NOT a unified-diff producer.

### Globals
- `const most = 128` (max block side for LCS; also max word-pair count), `const reach = 400` (max diagonal
  distance searched by `agree`), `const margin = 3`.
- `var table: [129][129]u8` file-level scratch LCS table, shared by `Walk.place` and `words` (single-threaded).
- `maskedLine` holds a function-static `Buf.init(64<<10)` (never freed) that returned slices point into.

### Public API
```zig
pub const Opts = struct {
    path: []const u8 = "",          // picks the lexer language (lex.langOf)
    context: usize = 1,             // unchanged rows shown around a change
    rows: usize = maxInt(usize),    // row limit (if total <= rows+4, everything is shown)
    cols: usize = 100,              // window width
    whole: bool = false,            // wrap long lines instead of cutting with "…"
    fill: bool = false,             // pad tinted rows with spaces instead of ESC[<n>X
    first: usize = 1,               // number of the first line
    color: bool = true,
    masked_file: ?[]const u8 = null,// the old file as the model may see it (redacted)
    masked_new: ?[]const u8 = null, // same for the new text
    edge: bool = false,             // tint rows to the full window width
};
pub const Facts = struct { plus: usize = 0, minus: usize = 0, places: usize = 0, hidden: usize = 0, cut: usize = 0 };
pub fn draw(b: *Buf, old: []const u8, new: []const u8, o: Opts) Facts
pub fn code(b: *Buf, s: []const u8, w: usize, lang: lex.Lang, st: *lex.State, base: look.Role,
            tint: look.Tint, mark: ?*const Mask, cut: bool, color: bool) [2]usize
```
- `draw`: appends the rendered diff to `b`; returns counts: added lines, deleted lines, number of separate
  change places, rows hidden by the row limit, rows cut at the right edge.
- `code`: renders ONE line `s` highlighted in at most `w` columns; returns `{bytes consumed (or s.len), columns
  used}`. Used by `draw` and by other modules (ui/tui code blocks; grep in ui.zig/tui.zig/tools.zig for
  `diff.code`). `Mask = std.StaticBitSet(1024)` is private but appears in `code`'s signature (callers pass null).

### Private helpers by job
- Line table: `Lines{s, at: []align(1) const u32}` with `n()`, `get(i)` (line without trailing "\n"s -
  `trimEnd(.., "\n")` removes ALL trailing \n, in practice one), `whole(i)`; `split(s, *Buf)` writes u32
  offsets (0, then end of each line; last line may lack "\n") into a Buf and reinterprets the bytes as u32s.
- Line diff: `Walk{x,y,ops}`: `run` (emit `same` while equal; else `agree` then `place`), `agree(i,j)` (for
  d=1..400, k=0..d: a=i+k, b=j+d-k; accept when 3 consecutive whole lines match, or both reach the end
  together; fallback: common suffix), `place(a0,a1,b0,b1)` (if either side >128 lines: all dels then all adds;
  else LCS via `table`, tie-break `table[i+1][j] >= table[i][j+1]` -> delete first). `Op{kind:u8 enum
  same/del/add, a:u32, b:u32}` appended as raw bytes to a Buf (extern-ish layout, 12 bytes).
  Line equality is on `whole()` (includes the newline: "b" != "b\n").
- Word diff: `tokens(s, *[96]Token)` (runs of [alnum _ >=0x80] = class 1, runs of ' ' = class 2, every other
  byte its own token), `words(x,y,*Mask,*Mask) bool` (false if either line >1024 bytes or has >=96 tokens; LCS
  over tokens; marks changed byte ranges; `join` bridges unmarked single-space gaps between marked runs; leading
  whitespace is unmarked; returns `kept*10 >= 4*min(solid(x),solid(y)) and kept>0` where kept counts matched
  non-space token bytes), `join`, `solid`.
- Cell layout: `piece` (uses `fit.spelled` for invisible characters unless tab, else `fit.piece`), `colsOf`.
- `number(b, ?n, w)`: right-aligned decimal or blanks.
- Masking: `maskedLine(l, masked_file, *from)`: if line `l` occurs verbatim as a line of `masked_file` at or
  after `*from`, advance and return `l` itself (pointer identity is the "not masked" signal used everywhere:
  `l.ptr != raw.ptr`); else copy to the static Buf, run `redact.scan` in place, return the scanned text if it
  had hits else the literal `"[REDACTED]"`.
- Quiet notes: `Quiet = enum{none, ends, blanks, both, secret}`; `unseen(x,y)` classifies two lines that differ
  only by trailing "\r" / spaces+tabs; `Block.quiet(...)` (per changed block; caches Wyhash-64 of hidden values
  of deleted lines, `hidden()` splits shown text on `redact.marker` and hashes the raw bytes each marker
  replaced); `say()` prints `\ the line above: <what>` / `\ the N lines above: <what>` wrapped to `room` with
  `ui.rowEnd`.
- `unended(l, line, drop)`: hides the "\r" when both files are entirely CRLF (`crlf(s)`: count("\n") ==
  count("\r\n")).

### Imports and symbols used
- `buf.Buf`; `fit.piece`, `fit.spelled`, `fit.Piece{cols,len,show:?[]const u8}`; `lex.Lang`, `lex.State`,
  `lex.Kind`, `lex.next`, `lex.skip`, `lex.langOf`; `look.Role`, `look.Tint` (.none,.add,.del,.add_word,
  .del_word), `look.on(role,tint,.{})`, `look.tinted`, `look.pretend` (tests); `redact.scan`, `redact.marker`;
  `ui.rowEnd`, `ui.cellsOf` (lazy `@import("ui.zig")` inside functions: diff -> ui is a soft back-edge; ui
  imports diff. Essential direction: ui/tui/tools -> diff. In Blood make `rowEnd` live in a lower module or
  pass it in).
- No syscalls, no files, no env vars, no external programs.

### Zig techniques needing thought
- `inline else => |k| @field(look.Role, @tagName(k))`: maps `lex.Kind` to the `look.Role` of the SAME NAME at
  comptime. Port as an explicit `match` table (lex.Kind variants other than `.plain` must each exist in Role).
- Reinterpreting Buf bytes as `[]align(1) const u32` / `[]align(1) const Op`: use `Vec<u32>` / `Vec<Op>`.
- Pointer identity `l.ptr != raw.ptr` to mean "was masked": return an explicit flag/enum instead
  (`Masked{text, changed: bool}`).
- `std.StaticBitSet(1024)` with `setRangeValue`, `isSet`: a `[u64;16]` or `Vec<bool>`.
- `std.hash.Wyhash.hash(0, bytes)`: only used for in-process set membership; any 64-bit hash works here
  (not persisted). NOTE: undo.zig persists a Wyhash in a directory name (see there).
- Saturating ops `-|`, `+|` are used deliberately (e.g. `o.rows +| 4`, `o.cols -| at`).
- `std.mem`: trimEnd, trim, trimStart, eql, indexOfScalarPos, indexOfNone, indexOfPos, count, endsWith,
  splitScalar, splitSequence(+peek); `std.fmt.bufPrint("{d}")`; `std.ascii.isAlphanumeric`.
- Function-static buffer and file-level `table`: module-level mutable state; in Blood pass a scratch struct.

### Output format (byte-for-byte; unit tests compare whole outputs)
Row = 3 spaces margin, line number right-aligned in `nw` columns (`nw` = 4, +1 for each factor of 10 that
`first + max(lines)` is >= 10000), then `" - "`, `" + "` or `"   "` (3 spaces for same rows, continuation rows
and for every row of a fresh file i.e. `old.len == 0`), then the code, then `"\n"` (colour: `ESC[0m\n`).
So with color=false: `"      1   a\n      2 - b\n      2 + B\n"`.
- Gap line (only after at least one row was printed): `" "` + (margin+nw-2 spaces) + `"⋯   {d} unchanged line{s}\n"`
  -> `"      ⋯   5 unchanged lines\n"`.
- Deleted rows carry the OLD line number (`first + op.a`), added/same rows the NEW (`first + op.b`).
- Notes at column `at = margin+nw+3`: `"\ no newline at the end"`, `"\ the line above: only line ends differ"`,
  `"\ the {d} lines above: only spaces and tabs differ"`, `"only spaces, tabs and line ends differ"`,
  `"a masked value changed"` / `"masked values changed"`.
- Context: with `context == 1` a same-row that is blank (only " \t\r") is not shown as context; a single same
  line between two changes is shown (`same == 1`); `places` counts changes preceded by >2 same lines (starts
  at 3 so the first change counts).
- Limit: `limit = total if total <= rows+4 (saturating) and rows>0 else rows`; rows beyond are counted in
  `hidden`, their lexer state is still advanced with `lex.skip`.
- Width: `room = max(cols -| at, 10)`; cut lines end in `"…"` (keeps the last position where col < w);
  `whole` wraps to continuation rows with blank number and 3 spaces. Tinted rows are padded to `widest`
  (min 60, at most cols; `edge` -> cols) by `ESC[{d}X` or spaces (`fill`).
- Invisible characters are spelled `\u{d}`, `\u{200b}`, `\x{ff}` (by fit.spelled); tabs expand (fit.piece).
- Pairing: within a changed block each del is paired with the first later add (within 64 ops, at most 128
  pairs) for which `words()` is true; the pair's masks tint changed words (`.add_word`/`.del_word`); no word
  marks on masked lines.

### Tests (4)
1 numbers/gaps/context; 2 row limit, fresh file, wide/tabbed/CJK cut, `whole` wrap, 6001-line file with
context 0; 3 CRLF handling, quiet notes, no-newline note, invisible characters, `cut` fact; 4 tint width
equal across a block for cols 50/70/200 and stronger word tint (needs `look.pretend`, `ui.cellsOf`).

### Blood notes (UNVERIFIED)
`pkg/diff` (`diff_lines`, `compare`) is a Myers-style diff; its edit script will NOT equal awl's
`agree`/`place` heuristic in ambiguous cases, and the unit tests pin exact rows (e.g. the tab test expects
all dels of a block then adds interleaved as shown). Port `Walk` literally (about 80 lines) instead of using
pkg/diff. Size: ~650 lines Blood. Risk: medium (pure logic, but exact layout, depends on fit/lex/look/redact).

---------------------------------------------------------------------------------------------------

## 2. undo.zig (1998 lines, 30 tests)

### Purpose
`/undo` and rewind. (a) File edits: before a turn first changes a file via the write/edit tools its bytes are
saved once in an in-memory log; undo restores/removes. (b) Shell commands: before a turn's first command and
after each, the working directory is snapshotted as a git tree in a private "shadow" repository
(`<sessions>/undo/<16 hex of Wyhash64(cwd)>`, own GIT_DIR, cwd as work tree; the project's .git is never
touched); undo diffs trees and restores blobs. (c) `AWL_CHANGES=on`: the same trees yield the
`[changed while it ran: ...]` note appended to a command's result.

### Globals (all file-level, single-threaded)
| name | type / init | role |
|---|---|---|
| `max_file` | `16<<20` | larger files are not saved |
| `log` | `Buf.init(512<<20)` | the undo log (records below) |
| `turn` | `u32 = 0` | current turn number |
| `first_ms` | `var u64 = 5000` | time limit of the session's first snapshot (tests shorten) |
| `next_ms` | 2000 | limit of later snapshots |
| `list_max` 100, `keep_days` 7, `stale_days` 30, `day` 86400, `note_max` 20, `restore_max` 256<<20 | consts | |
| `shell` | `enum{unknown,on,off} = .unknown` | command tracking state |
| `shell_why` | `[]const u8` | reason when off (static strings or sandbox.gitReady's message) |
| `shell_said` | bool | the "not tracked" line was printed once |
| `first_snap` | bool = true | next `tree()` is the session's first |
| `pub var changes_on` | bool = false | AWL_CHANGES=on (set by main/agent; READ by tools.zig) |
| `last_tree` `[40]u8`, `last_tree_ok` | | last successful tree hash |
| `git_b[64]`,`git` | `[:0]const u8` | absolute path of git (`sys.systemTool("git")`) |
| `work_b[4096]`,`work` | | cwd at shellInit |
| `dir_b[600]`,`shadow` | | shadow repository path |
| `env_b[8][700]`,`env[16:null]` | | environment for git |
| `lock_fd` | i32 = -1 | `<shadow>/lock`, flock LOCK_SH for the session |
| `skipped` | `Buf(1<<20)`, `skipped_said` | NUL-separated paths over 16 MB |
| `unread` | `Buf(1<<20)` | NUL-separated unreadable paths |
| `race_hook` | `?*const fn() void` | test hook inside `openParent` |
| `timed_out` | bool | last runGit hit its deadline |
| `left_seq` | u32 | sequence for `left-<n>` files |

### Log record format (in-memory only, little-endian, packed by hand)
`turn u32 | kind u8 | path_len u16 | len u32 | path | bytes` (header 11 bytes). kind 0 = file did not exist
(len 0), 1 = file bytes, 2 = shell record: no path, bytes = 84 bytes: first tree (40 hex), last tree (40 hex),
`left_seq` u32 LE. `shellAfter` overwrites bytes[40..80] in place; `giveUp` copies first over last.
A unit test pins `log.len == 11 + 84` after one `shellBefore`. In Blood: a `Vec<Record>` enum is fine
(nothing external reads the bytes) - but keep the 512 MB cap semantics ("log full: drop the record").

### Public API
```zig
pub fn newTurn() void                    // turn += 1
pub fn current() u32
pub fn newest() u32                      // newest turn with live records (0: none); shell record live iff trees differ
pub fn undoFrom(from: u32, write: *const fn ([]const u8, []const []const u8, *Buf) bool, out: *Buf) usize
pub fn snapshot(path: []const u8) bool   // save path once per turn; false = too large/unreadable (change still happens)
pub fn undo(write: *const fn ([]const u8, []const []const u8, *Buf) bool, out: *Buf) usize
pub var changes_on: bool
pub fn shellBefore() void                // before a command (TUI only; caller decides)
pub fn shellAfter() void                 // after a command, and after a write/edit ("the tools move the last tree")
pub fn noteSnap() void                   // snapshot without an undo record (AWL_CHANGES under -p)
pub fn copyLast(tb: *[40]u8) bool        // last successful tree hash
pub fn gitName(p: []const u8, buf: []u8) []const u8   // path as git names it (relative to work)
pub fn appendChanges(out: *Buf, before: *const [40]u8, after: *const [40]u8, had_read: *const fn ([]const u8) bool) void
```
`write(path, parts, err_buf) bool` is tools.zig's atomic file writer passed in as a callback (keeps undo free of
a tools import; in Blood pass a closure/trait - closures cannot be stored in locals/fields per SKILL.md, but
passing as a parameter is fine).

### Private helpers by job
- Log: `Rec`, `at(off)`, `live(r)`, `shellRec(turn)`, `leftFile(buf, rec)`.
- Path identity: `relPath(p, buf)` = `sandbox.resolve(sandbox.absolute(p, base, ..), buf)` made relative to
  `work` (or getcwd); `sameFile(saved, path, key)` (string equal, else resolved equal; key `"/nonexistent"` =
  unresolvable is never equal); `plainPath` (no "", ".", "..", ".git", part > 255).
- Shadow repo: `shellInit`, `skipDir(cwd, home, state)`, `setup(state)`, `inShadow`, `own` (`<shadow>/s-<pid>-<name>`),
  `stopShell(why)`, `prune`, `pruneStale`, `eachEntry(dir, fn(dfd,name))` (raw getdents64), `spawnWait` (fork/execve
  `rm -rf -- <dir>` with EMPTY env), `writeFile(path, bytes, append)` (0600).
- git runner: `runGit(args, in_file, out_buf, deadline_ns) ?u8` (fork, /dev/null stdin or file, pipe stdout,
  stderr /dev/null, chdir(work), `sandbox.execGit` when the sandbox is on else `execve(git, argv, env)`;
  parent polls with deadline, kills with SIGKILL on timeout/full buffer, removes `s-<pid>-index.lock`, returns
  null), `tree(*[40]u8)`, `leaveOut(deadline)`, `probe(p)`, `excludeLine`, `inList`, `covered`, `emptyDir`.
- Change note: `nextName`, `addPath`.
- Shell undo: `Info`, `Plan` (StringHashMap keyed by slices into `plan.d`), `Action`, `Item`, `nextRaw`,
  `diffInto`, `deadlineFor`, `shellUndo`, `guarded`, `readAll`, `giveUp`, `nextBlob`.
- Safe file ops: `openParent(path, make)` (walk from `work` one component at a time with
  O_DIRECTORY|O_NOFOLLOW, mkdirat 0755 when `make`), `leafOf`, `putBack(path, mode, bytes)` (tmp name
  `.awl-undo-<pid>` in the target dir; symlinkat for mode 120000; else O_CREAT|O_EXCL|O_NOFOLLOW 0600, write,
  fchmod(perm) where perm = existing regular file's mode&0777 else 0644, 100755 -> `perm | (perm & 0444) >> 2`,
  otherwise `perm & ~0111`; renameat over leaf), `removeAt(path, dir)`.

### Imports
- `sys`: `open(path, flags, mode)` (errors incl. `error.NotFound`), `close`, `read`, `writeAll`, `readFile(path, buf)`,
  `exists`, `z(buf, s)` (NUL-terminate), `systemTool(name, buf) ?[:0]const u8`, `getenv`, `wallSec()`, `nowNs()`,
  `check(rc)` (errno -> error, incl. `error.Interrupted`), `unblockAll()` (signal mask in child), `configPath(buf,
  "git/ignore")`, `envp` (tests).
- `session`: `dirPath(buf) ?[]const u8` (the sessions folder), `mkdirs(path)`.
- `sandbox`: `on`, `gitReady(shadow) ?[]const u8` (null = ready, else why not), `execGit(&argv, &env, work.ptr)`,
  `hiddenPaths()`, `resolve`, `absolute`, `guardedPath`, `userHidden`; tests: `findHidden`, `enforce`, `root`.
- `buf.Buf`.
Direction: tools/agent/tui -> undo -> {session, sandbox, sys}. undo does not import tools (callback).

### OS facilities
Raw Linux syscalls via `std.os.linux`: statx (AT_EMPTY_PATH; masks SIZE/MTIME/MODE/TYPE), getcwd, getpid,
open/openat (O_PATH, O_DIRECTORY, O_NOFOLLOW, O_CLOEXEC, O_NONBLOCK, O_CREAT|O_EXCL, O_APPEND, O_TRUNC),
getdents64 (manual dirent64 parsing), unlink/unlinkat (AT_REMOVEDIR), link, rename/renameat, symlinkat,
mkdirat, fchmod, faccessat (with AT_SYMLINK_NOFOLLOW = faccessat2; ENOSYS fallback), flock (LOCK_SH=1, LOCK_EX=2,
LOCK_NB=4), pipe2(O_CLOEXEC), fork, dup2, chdir, execve, exit_group, poll, kill(SIGKILL), wait4 (EINTR loop),
WIFEXITED/WEXITSTATUS; tests: readlink, dup, getrlimit/setrlimit.
Blood has no fork in std as far as SKILL.md shows (`std.sys.run_bytes` exists; FFI via `std.os.Libc` is NOT in
`Host`). The fork/exec-with-custom-fds-and-deadline pattern, the *at() family and flock are the main risk:
they need the syscall/FFI layer the sys-cluster provides. UNVERIFIED what Blood offers.

### Files, env, programs
- `<state>/undo/<%016x of Wyhash64(seed 0, cwd)>/` where `<state>` = `session.dirPath()` (normally
  `$XDG_STATE_HOME/awl/sessions` or `~/.local/state/awl/sessions`). tests/sandbox.sh and e2e.sh reference
  `.../awl/sessions/undo/<16 hex>/` (they check that the directory exists / is hidden from commands, not the
  hash value; `pruneStale` only requires names of length 16). A Blood port may use a different 64-bit hash
  only if old shadow repositories need not be reused; to keep them, implement Wyhash (Zig std's final v4.x
  variant, seed 0) exactly. RECOMMENDED: implement Wyhash once in a shared module.
- Inside the shadow repo: `empty/` (GIT_EXEC_PATH and PATH point here so git can run nothing), `info/attributes`
  = `"* -text -eol -ident -filter -working-tree-encoding -diff -merge\n"`, `too-big` (mtime < 1 day => skip folder),
  `lock`, `index` (shared, hard-linked to `s-<pid>-index` at start, replaced by link+rename of `s-<pid>-next`
  after every successful tree), `s-<pid>-exclude`, `s-<pid>-in` (stdin for git), `s-<pid>-left-<n>`,
  `s-<pid>-index.lock`, `refs/undo/<wallsec>-<pid>-<turn>-now` and `-b<i>`.
- Env READ: `HOME` (sys.getenv), XDG paths through session/sys. Env given to git (exactly, in this order):
  `GIT_DIR=<shadow>`, `GIT_WORK_TREE=<work>`, `GIT_INDEX_FILE=<shadow>/s-<pid>-index`, `GIT_EXEC_PATH=<shadow>/empty`,
  `PATH=<shadow>/empty`, `GIT_CONFIG_VALUE_0=<shadow>/s-<pid>-exclude`, `GIT_CONFIG_NOSYSTEM=1`,
  `GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_COUNT=1`, `GIT_CONFIG_KEY_0=core.excludesFile`, `LC_ALL=C`.
- `AWL_SANDBOX_HIDE` (through `sandbox.hiddenPaths()`): hidden paths under work are appended to the exclude file.
- `~/.config/git/ignore` (via `sys.configPath`) is copied into the session's exclude file (max 64 KiB).
- git invocations (argv after `git`):
  `init -q --template=`; `prune --expire=now`; `ls-files -z -o -m --exclude-standard`;
  `update-index -z --force-remove --stdin` (stdin = s-pid-in); `add -A --ignore-errors` (exit 0 or 1 accepted);
  `write-tree` (stdout: 40 hex + "\n"); `ls-files -z -o --directory`;
  `diff-tree -r -z --name-status -M <a> <b>`; `diff-tree -r -z --no-renames --raw <a> <b>`;
  `ls-files -z -o -i --exclude-standard`; `update-ref --stdin` (lines `update refs/undo/... <sha>\n`);
  `cat-file --batch-check` and `cat-file --batch` (stdin = list of shas).
  Also `rm -rf -- <dir>` (`sys.systemTool("rm")`).
- SHA-1 object names are assumed (40 hex) everywhere.

### Algorithms to keep
- `snapshot`: dedupe per turn by `sameFile`; open with O_NONBLOCK (a FIFO must not hang - tests/sandbox.sh:376);
  NotFound -> kind 0 record; other open errors -> false; statx size > 16 MB -> false; short read -> drop record.
- `undo` order: (1) one-time notices; (2) `newest()`; (3) if the turn has a live shell record -> `shellUndo`
  (null => return 0, turn stays but its trees were equalised by `giveUp`); (4) file records of the turn in log
  order, skipping those saved AFTER the first command that changed the same path (`plan.paths[rel].rec`, `off >
  rec`); (5) unlink the turn's `left-<n>` files; truncate log at the turn's first record.
  NOTE step 5 walks from `first` to the end and truncates everything from `first` - records of the newest turn
  are always the log's tail.
- `tree`: sandbox.gitReady first; deadline first_ms/next_ms; `leaveOut` then `add -A` then `write-tree`; on
  success publish index for the next session; on failure unlink own index, maybe touch `too-big`, `stopShell`.
- `shellBefore`: new record only when the current tree differs from the turn's last record's last tree;
  writes the left-out list (`ls-files -z -o --directory`, empty dirs stored without the trailing "/").
- `shellUndo`: as documented in the source comment (lines 956-967); decisions in order: skip (write record older
  than the command) / guarded (path contains ".awl-refused" or sandbox.guardedPath/userHidden) / big /
  unreadable / between / changed / (sha all zeros: existed or remove) / restore. Items sorted by path bytes.
  Removals first, then messages, then restores in sorted order consuming `cat-file --batch` output sequentially.
  HashMap iteration order does not matter because of the sort; but `plan.at(e.path)` keys point into `plan.d`
  (a 256 MB reserved Buf that must not move).

### Messages (byte-for-byte; tests/tui.py and unit tests grep these)
```
(changes made by commands are not tracked in this session: {why})\n
not tracked (over 16 MB): {path}\n
restored {path}\n
could not restore {path}: {err}\n            (file records)      could not restore {path}\n   (shell)
removed {path} (created by that turn)\n
{path} (created by that turn) was already gone\n
could not remove {path}\n
left alone (changed since that turn): {path}\n
left alone (changed between that turn's commands, not by them): {path}\n
left alone (it was there before that turn, untracked): {path}\n
left alone (over 16 MB, not tracked): {path}\n
left alone (unreadable during the session, not tracked): {path}\n
left alone (guarded): {path}\n
and {d} more\n
left in place (new since that turn's command changed a .gitignore that ignores it): {path}\n
and {d} more left in place\n
more than {d} MB to put back at once\n
could not undo what commands changed in that turn ({why}); nothing was changed. /undo again to undo the rest of that turn without it\n
```
`why` strings: "git is not installed", "the working directory is unknown", "no HOME or XDG_STATE_HOME",
"the working directory is /", "the working directory is your home folder", "the working directory holds awl's
own state folder", "its shadow repository could not be made", "a session's first snapshot of this folder took
over 5 s in the last day (it is too big)", "a snapshot of the working directory took too long (it is too big)",
"git could not snapshot the working directory", "git could not list what the snapshot leaves out", "could not
write to the shadow repository", "git failed".
Change note: `"\n[changed while it ran: " + entries joined by ", " + ("," " and {d} more" => ", and {d} more") + "]"`;
entry = `+path` (A), `-path` (D), `~path` (anything else), `old -> new` (R/C, no sign), each optionally followed
by `" (you read it)"`; "\n"/"\r" in paths become spaces; at most 20 entries; nothing at all when no entries.
e2e.sh section 2f asserts on `[changed while it ran:` and on existence/absence of `sessions/undo`.

### Zig techniques
Fixed stack buffers with `bufPrintZ` (sentinel-terminated strings for syscalls); `[N:null]?[*:0]const u8`
argv/env arrays; anonymous-struct function literals as callbacks (`eachEntry`); `ArenaAllocator` over
page_allocator for the plan; `std.StringHashMap`; `std.ArrayList`; `std.sort.heap` with `std.mem.lessThan`;
`std.mem.readInt/writeInt` LE; `std.mem.copyForwards` (overlapping in-place compaction); `allEqual`;
`std.fmt.parseInt`; `std.fs.path.basename/dirname`; `{x:0>16}` formatting; destructuring assignment in tests.

### Tests (30)
Pure: skipDir; parsers (`nextRaw`, `nextBlob`, `covered`, `excludeLine`, `plainPath`). File-only: restore
newest turn then older; a file named two ways saved once. With real git in /tmp/awl-undo-<pid>-<name>
(`Fix` fixture; skipped when git is missing): basic command undo (modes, symlink, folders), nested repository
never run (fsmonitor), never remove pre-existing untracked/ignored, bytes exact despite .gitattributes,
changed-since, symlink-swap race, path spelled another way, git failure leaves all, unreadable files/folders
(R2, X1, X4), between-commands (R3), command-write-command (R5), guard (R6), rewind past failed turn, left-out
list not in log, timeouts (slow fake git; too-big marker for a day), missing blob (X6), refs/undo contents,
.gitignore-hidden files named, folder replaced by file/link, probe under RLIMIT_NOFILE, AWL_CHANGES notes,
AWL_SANDBOX_HIDE.

### Size / risk
~900 lines of Blood for the code, ~700 for tests. Risk HIGH: process spawning with deadline, fd-relative
syscalls without following links (security property), flock, hard links; needs sandbox.execGit and a syscall
layer. Pure parts (parsers, plan, messages) are easy.

---------------------------------------------------------------------------------------------------

## 3. log.zig (2489 lines, 17 tests)

### Purpose
The `awl log` subcommand: reads session `.jsonl` files back and prints (a) a list of sessions, (b) one
session's timeline plus summary footer, (c) `--approvals` report, each as text or `--json` lines. Core pieces
are reusable: `Rec` (flat-record field reader), `Reader` (session text -> `Event` stream), `Stats` (totals),
`Zone` (time zone from TZ / TZif file / POSIX rule), `fmtDur`. The TUI/dash use Reader+Stats+timeline too.

### Globals
- `usage` (multi-line string printed by `-h`, byte-for-byte; see source lines 20-37).
- `var files_b: [512][]const u8` storage for `Stats.files` ("one Stats at a time uses it").
- `var zone_file: [16384]u8` the TZif bytes a `Zone` points into (one zone per process).
- `var out_scrub = true`, `out_color = false`, `out_c2 = false`: state for `flush`.
- consts: `dim="\x1b[2m"`, `red="\x1b[31m"`, `bold="\x1b[1m"`, `plain="\x1b[0m"`, `candidate_n = 2`.

### Public API
```zig
pub const Rec = struct { raw: []const u8 = "", mem: ?*std.heap.FixedBufferAllocator = null, clean: bool = false,
    pub fn has(r, key) bool
    pub fn opt(r, key) ?[]const u8      // string value, escapes decoded (into mem) / bare token for numbers
    pub fn str(r, key) []const u8       // opt orelse ""
    pub fn num(r, key) ?u64             // parseInt base 10 of the raw token (a quoted number also parses!)
    pub fn flag(r, key) bool            // raw token == "true"
};
pub const Kind = enum { session, start, prompt, reply, tool, request, approval, mode, network, model, context, end };
pub const Event = struct { kind: Kind, t: ?i64 = null, rec: Rec = .{}, text: []const u8 = "", reasoning: []const u8 = "",
    calls: []const Call = &.{}, name: []const u8 = "", args: []const u8 = "", status: []const u8 = "", exit: ?u32 = null };
pub const Call = struct { name: []const u8, args: []const u8 };
pub const Reader = struct { ...; clean: bool;
    pub fn init(r: *Reader, text: []const u8) void     // reserves a 1 GiB Buf as bump arena
    pub fn deinit(r: *Reader) void
    pub fn next(r: *Reader) ?Event };
pub const Stats = struct { ...fields listed in source 281-323...; pub fn add(st: *Stats, e: *const Event, a: Allocator) void };
pub fn parseStamp(t: []const u8) ?i64          // "2026-12-12T18:03:11.482Z" -> ms since 1970; years 1970..9999 only
pub var/const Zone = struct { pub fn load(z:*Zone) void; pub fn offset(z:*const Zone, secs:i64) i64; (private: file, fmt, name, dayStart, parseRule...) };
pub fn fmtDur(ms: u64, b: []u8) []const u8     // 850ms, 12.3s, 4m05s, 2h07m, 3d04h
pub const Opts = struct { full: bool = false, color: bool = false, zone: *const Zone };
pub fn timeline(o: *Buf, e: *const Event, st: *const Stats, opts: Opts, day: *i64, a: Allocator) void
pub fn footer(o: *Buf, st: *const Stats, opts: Opts) void
pub fn jsonEvent(o: *Buf, e: *const Event) void
pub const Approvals = struct { a: Allocator, ...; pub fn add(r:*Approvals, text: []const u8) void };
pub fn printApprovals(o: *Buf, r: *Approvals) void
pub fn main(argv: []const [*:0]const u8) u8     // args AFTER "log"; returns the exit code (0, 2)
pub fn row(o: *Buf, opts: Opts, index: usize, st: *const Stats, t0: ?i64, t1: ?i64) void
```

### Rec.val: the hand-written flat JSON walker (exact behaviour)
Starts at index 1 (after `{`). Loop while `j[i] == '"'`: key = up to the next `"` (keys never contain escapes);
must be followed by `:`; value is either a quoted string (scan to the unescaped `"`, a backslash skips one
byte; unterminated => null "torn") or a bare token up to `,` or `}` (so nested objects/arrays are NOT
supported - records are flat). Return the string body still escaped, or the bare token. After a value: `,`
continues, anything else returns null. `opt` unescapes via `agents.unquote(v, buf)` only when a backslash is
present; with `clean`, control bytes (<0x20, 0x7f) become spaces. `num` of `"ttft_ms":null` is null but
`has("ttft_ms")` is true (Stats relies on this distinction).

### Reader.next: state machine (exact rules)
Per line (split on "\n"; `redo` re-delivers a line after emitting a synthesized event):
1. Skip lines not of the form `{...}` (torn by a crash).
2. Lines starting with `{"awl":` are records. No `"t"` => the meta line: emit `.session` if it is the first
   line or has `"cwd"`, else skip.
3. record kind `tool` with a `"then"` key (AWL_PLAN step): emit `.tool` immediately, name "bash", status from
   the record, exit from the record.
4. kinds `request`, `start`, `prompt`, `end`: first flush `unanswered()` (a call of the last reply with no
   result => `.tool` event with status "unfinished" or the pending tool record's status), re-doing the line.
5. Any kind except `approval`: if the pending record is a request, emit it as `.request` (re-do the line).
6. `prompt`, `tool`, or `request` without `"error"`: stash as `pending`, continue.
7. Otherwise map kind string to `Kind` (`request` -> .request; unknown -> skip; session/reply/prompt/tool skip)
   and emit with `t = parseStamp(str("t"))`.
8. Non-record line: parse as `session.Json` message (`std.json.parseFromSliceLeaky`, unknown fields ignored;
   parse failure => skip). role user/assistant/tool -> want "prompt"/"request"/"tool"; other roles skipped
   (system). For user/assistant first flush `unanswered()`. If `pending.awl == want` attach it (rec, t) else if
   pending is a request emit it first. assistant => `.reply` with reasoning (`reasoning_content`), calls
   (name passed through `oneLine` when clean), `next_call = 0`. tool => `.tool`, name/args from the next
   unconsumed call; record's `tool`/`status`/`exit` override; with no status `statusFromText`.
9. At end of text: `unanswered()` until null, then `takeRequest()`.
`statusFromText` (sessions from before records) maps result openings to statuses - the list of openings is a
cross-module contract with tools.zig/agent.zig result wording: "not run: ", "not read: ", "not written: ",
"Plan mode: ", "too many background jobs" -> refused; "The user declined" -> declined; "invalid arguments for "
-> invalid; "unknown tool: " -> unknown; "[not run: " -> cut; "[skipped: " -> skipped; contains
"[interrupted by user]" -> interrupted; bash and contains "\n[timed out after " or "\n[still running after "
-> timeout; bash and starts "started background job " -> background; "wrote "/"edited "/"replaced " -> ok;
bash and last "\n[exit N]" -> failed with exit N.

### Stats.add rules
See source 331-427 (port literally). Key points: `last = t + ms` except for `end`; notes by awl (`by == "awl"`
or, without a record, text starting with "[awl: ", "[Your last reply hit", "[Earlier work, summarized",
"[Context reset:") are not prompts; `first_prompt = afterNotes(text)` (strip a leading `[...]\n\n`);
request/reply without a record are not counted; `purpose == "summary"` outside a run goes to `compact_ms`;
retry gap = next request's t minus (failed request's t + ms); tool statuses that mean "did not run":
refused, declined, invalid, cut, skipped, unknown, unfinished; files: write/edit with status ok, path via
`arg()` which tries awl's key then `tools.arg_aliases` (pairs `{alias, canonical}`); 512 distinct max.

### Private helpers by job
- Time: `nameTime` (file name `YYYYMMDD-HHMMSS-...` UTC), `daysFromCivil`, `civil` (Hinnant), Zone internals
  (`file` parses TZif v2+: skips the v1 block, reads 64-bit transitions, indices, 6-byte ttinfo, footer rule;
  `ruleOffset`, `whenSecs` (M/J/n forms), `parseRule`, `skipName`, `hms`, `when`, `dayStart`, `fmt`, `name`),
  `dayRange` ("today"/"yesterday"/YYYY-MM-DD validated by round-trip).
- Printing: `paint`, `block` (indent 4; folds after `keep` lines unless `--full` with
  `"    … {d} more lines (--full)"`; cuts lines at 400 bytes on a UTF-8 boundary + "…"), `scrub`, `addLines`,
  `cutAt`, `oneLine`, `clock` (prints `── YYYY-MM-DD ──\n\n` on a day change, then `HH:MM:SS  `; unknown time
  `--:--:--  `), `byWord`, `noEnd`, `requestTail`, `tokRate`, `otherMs`, `padTo`, `right`, `jsonRow`.
- Files: `File.read` (whole file into a 2 GiB-reserved Buf, mtime via statx, then `redact.scan` in place when
  `redact.on`), `names` (getdents64, keep `*.jsonl` with name <= 72, sort DESCENDING bytewise, NUL-separated),
  `isDir`.
- Search: `lower`, `find` (ASCII case-insensitive), `matches` (at most 5 shown per session).
- Approvals: `Group`, `Refuse`, `Pending`, `groupKey`, `pathPattern`, `urlHost`, `callLine`, `medianMs`,
  `lessGroup` (kind asc, n desc, key asc), `showApprovals`.
- CLI: `Filter`, `flush` (writes when >= 64 KiB or forced; scrubs; on write error `sys.exit(0)`), `fail`
  (stderr `awl log: ...\n`, returns 2), `show`.

### Imports
- `sys`: getenv, readFile, open, close, read, writeAll, stdout, stderr, isatty, exit, wallSec, exists, check.
- `session`: `Json` (message struct for std.json), `dirPath`, `stamp(ms, buf)`.
- `buf`: `Buf`, `bufm.str(o, s)` (append s as a JSON string literal with quotes).
- `jint.Str` (wrapper type whose `.v` is the string; fields of session.Json use it).
- `redact`: `on`, `scan`.
- `agent.fmtTokens(n, buf)` (soft back-edge log -> agent just for a number formatter: move `fmtTokens` to a
  leaf module in the port).
- lazy: `agents.unquote`, `agents.field` (flat-JSON string field extractor), `tools.arg_aliases`,
  `tools.commandPrefix`. Essential direction: main/tui/dash -> log -> session; the agents/tools/agent edges are
  only for small pure helpers and should be broken by moving those helpers down.

### OS / env / files
Env: `TZ`, `NO_COLOR` (color only when stdout is a tty and NO_COLOR is unset or empty), `AWL_REDACT` (`off`
disables redaction), HOME/XDG_STATE_HOME via `session.dirPath`. Files: `/etc/localtime`,
`/usr/share/zoneinfo/<TZ>`, `<sessions>/*.jsonl`. Syscalls: open, statx(mtime), read, getdents64, getcwd, write.

### CLI behaviour (tests/e2e.sh 3510-3840 compare whole outputs)
- Arguments: see `usage`. Errors exit 2 with one stderr line (exact):
  `awl log: {a} takes a value (awl log -h)`, `awl log: --since takes today, yesterday or YYYY-MM-DD, not "{s}"`,
  `awl log: -g takes at most 256 bytes`, `awl log: -n takes a number, not "{s}"`,
  `awl log: unknown option {s} (awl log -h)`, `awl log: {s} is not a day of the calendar`,
  `awl log: one session at a time: "{s}", then "{s}"`,
  `awl log: no HOME or XDG_STATE_HOME: cannot find the sessions folder`,
  `awl log: {s} is not a folder of session files (awl log --approvals DIR)`,
  `awl log: no session {number |named }{w} in {d} ({count} there; \`awl log\` lists them)`,
  `awl log: {d} sessions start with {s}: give more of the name (\`awl log\` lists them)`, `awl log: cannot read {p}`.
- SESSION resolution: contains '/' or names an existing file with extension => a path; else a number (< 8
  chars, > 0) = index in the newest-first list (counting ALL sessions, even those the list would skip), else a
  name prefix (must be unique).
- List: header (dim) `   #  started           took    project           model               turns tools files  tokens  first prompt`;
  default limit 30 when unfiltered; sessions with no prompt, tool or request are skipped; `--since` stops at
  the first older name; `--here` checks that the first line ends with `,"cwd":<json string>}`; trailer
  `no sessions{ match} in {d}\n`, `({d} older not shown: -n 0 lists every session)\n`,
  `       … {d} more matching lines (awl log {index})\n`.
- `row` format: `{index: >4}  ` + started(16) + 2sp + took(6) + 2sp + project basename(16) + 2sp + model(18) +
  2sp + prompts right 5 + tools right 6 + files right 6 + 2sp + tokens right 6 + 2sp + `[agent] `/`[sub] `
  (ui "bg"/"sub") + first prompt (72 bytes) + optional `  [N failed, N timed out, N refused, N declined,
  stopped mid-run]`. Example pinned by a unit test:
  `"   7  2026-12-11 23:59  9.3s    proj              m2                      1     3     1    1.5k  fix the tests  [1 failed, 1 declined]\n"`.
  `padTo` counts code points, replaces control bytes by space, ends with "…" when cut.
- Timeline/footer: every wording in `timeline`, `requestTail`, `footer` is pinned by the unit test "reader and
  timeline" (source 1996-2048) and e2e. Port the format strings verbatim (they contain `·`, `↑`, `↓`, `…`,
  `──`, `→`, `⋯`-like UTF-8 literals).
- JSON: `jsonEvent` emits `{"type":"<kind>"` + the record's raw text from `,"t":` to before its `}` (i.e. the
  record's own fields verbatim, in written order) or `,"t":null`; then message fields. `jsonRow` field order is
  fixed (source 1890). `{?d}` prints `null` for none.
- Scrubbing: all output goes through `scrub` unless `--json` into a non-tty. C1 controls split across flush
  chunks are handled with `out_c2`.

### Zig techniques
`std.json.parseFromSliceLeaky` into a struct with optional fields and custom `Str` type (jsonParse hook in
jint.zig) - in Blood: `@derive(std.Json)` struct or `std.json.Cursor` (UNVERIFIED whether unknown fields are
ignored by default and whether a raw-string type exists); FixedBufferAllocator over a 1 GiB virtual
reservation (a bump arena: `provide { std.mem.Arena }` or plain owned strings); slices into the input text
everywhere (Blood: views do not keep buffers alive - keep the file text alive for the Reader's life, or copy);
`std.meta.stringToEnum`; `@tagName`; `std.mem.bytesAsSlice([72]u8, ..)` + `std.sort.pdq` (fixed-width rows
sort; any sort of strings descending works: names are compared as zero-padded 72 byte rows == plain bytewise
compare with shorter-prefix-first... NOTE zero padding makes "ab" < "abc", same as lexicographic);
`std.unicode.utf8ByteSequenceLength`, `utf8CountCodepoints`; `@divFloor`/`@mod` on i64 (floored semantics matter
for negative offsets); tuple-returning function `groupKey`; `comptime f` format string in `fail`.

### Tests (17)
tokRate; requestTail cases; stamps/civil/fmtDur; POSIX TZ rules (US, EU, AU, `<+0530>-5:30`, UTC0, invalid);
TZif file (skips when zoneinfo absent); full fixture timeline+footer+row; model switch; killed mid-run
(unfinished calls, no end, JSON); summary time buckets (5 cases) incl. jsonRow substrings; pre-record session
text and JSON; jsonEvent on fixture; Rec fields incl. torn record; scrub; search; files written each once
(40 files, "f31, 8 more)"); arg aliases; approvals report.

### Size / risk
~1500 lines Blood + ~600 tests. Risk medium: pure text processing, but huge amount of exact output and a
streaming state machine; needs JSON message parsing identical in leniency to std.json with
ignore_unknown_fields (duplicate keys, escapes, \u surrogates).

---------------------------------------------------------------------------------------------------

## 4. session.zig (1208 lines, 13 tests)

### Purpose
The session store. One conversation = one append-only JSONL file
`<dir>/<YYYYMMDD>-<HHMMSS>-<pid>[_<seq>].jsonl` (UTC), `<dir>` = `$XDG_STATE_HOME/awl/sessions` or
`$HOME/.local/state/awl/sessions`. Line 1 is the meta line; every other line is either an OpenAI-style chat
message (`{"role":...}`) or a record (`{"awl":"<kind>","t":"<stamp>",...}`). Also: the "view" (plain-text
mirror the model can grep), resume (`load`) with repair of calls that never got results, rewind copy,
subagent session files, per-file locking, session listing, and the shared prompt history file.

### Globals
| name | role |
|---|---|
| `pub var fd: sys.fd_t = -1` | the open session file (O_APPEND); -1 = sessions off |
| `pub var path_b[512]`, `pub var path` | its path |
| `pub var cwd_b[4096]`, `pub var start_cwd = "."` | cwd at startup (copied by setMeta) |
| `pub var meta_b[8192]`, `pub var start_meta` | the meta line for new files |
| `pub var on_lost: ?*const fn () void` | called once per file when it cannot be created/written (set by main) |
| `var lost`, `var torn` | said-once flag; last write stopped inside a line |
| `pub var on_start: ?*const fn (how: []const u8) void` | writes the `start` record (agent.sessionStart; set by main); how = "new"/"resume"/"rewind" |
| `var rec = Buf.init(1<<16)` | the record under construction (`event`/`eventEnd`) |
| `newFile.S.sec/next` (function statics) | per-second sequence for file names |
| `pub var lines: u32` | number of lines in the session file (line numbers are cited to the model) |
| `var view_fd`, `view_b`, `pub var view_path`, `pub var view_lines: u32`, `pub var view_on` | the view file `<dir>/view-<pid>.txt` |
| `pub var filled: usize`, `pub var cut: bool`, `pub var dropped: usize` | what the last `load` repaired / truncated / left out |
| `pub const no_result` | `"[no result: awl was stopped (killed or crashed) before this call finished; it may have run in part or not at all. Check before running it again.]"` |

### Public API
```zig
pub fn dirPath(buf: []u8) ?[]const u8
pub fn mkdirs(p: []const u8) void                         // mkdir -p, mode 0700, errors ignored
pub fn setMeta(model: []const u8, cwd: []const u8) void   // builds {"awl":"<version>","model":<json>,"cwd":<json>}
pub fn restart() void                                     // close + create(start_meta)  (/new)
pub fn create(meta: []const u8) void                      // new file, write meta, on_start("new")
pub fn stamp(ms: i64, out: *[24]u8) []const u8            // "2026-10-22T15:26:14.007Z"
pub fn event(kind: []const u8, t_ms: i64) ?*Buf           // begin a record; null when sessions are off
pub fn eventEnd() void                                    // close with '}', redact, append; dropped if > 64 KiB
pub fn newFile(buf: []u8, out: *[]const u8) ?sys.fd_t     // O_WRONLY|O_CREAT|O_EXCL|O_APPEND 0600; retries _1.._99 on EEXIST
pub fn newChild(buf: []u8, parent: []const u8) ?[]const u8// subagent file: meta with ,"parent":<json> inserted before ,"cwd":
pub fn isChild(p: []const u8, current: []const u8) bool
pub fn size(p: []const u8) u64
pub const Usage = struct { requests: u64 = 0, in: u64 = 0, out: u64 = 0, cached: u64 = 0 };
pub fn usageSince(p: []const u8, from: u64) Usage         // sums ,"in": ,"out": ,"cached": of {"awl":"request" lines after byte `from`
pub fn append(json: []const u8) void                      // ONE writev(json, "\n"); lines += 1
pub const Rec = struct { n: u32 = 0, at: u32 = 0, len: u32 = 0, todo: bool = false, awl: bool = false };
pub const Call = struct { name: []const u8, args: []const u8 };
pub const Msg = struct { role: []const u8, text: []const u8, calls: []const Call = &.{}, of: ?Call = null };
pub fn record(json: []const u8, m: Msg) Rec               // append + view; Rec.n = line number
pub fn recordJson(json: []const u8) Rec                   // same, parsing json for the view
pub fn dropView() void                                    // at exit: close + unlink the view
pub const Content = struct { v: []const u8, pub fn jsonParse(...) };   // string or [{type,text}|{type:"image_url"}] -> text, images "[image]", parts joined by "\n"
pub const Json = struct { role: Str, content: ?Content = null, reasoning_content: ?Str = null, tool_call_id: ?Str = null,
    tool_calls: ?[]const struct { id: Str = "", function: struct { name: Str = "", arguments: Str = "" } = .{} } = null };
pub fn restartCopy(upto: u32) bool                        // rewind: new file with lines 2..upto-1
pub fn locked(p: []const u8) bool                         // flock(LOCK_SH|LOCK_NB) == EAGAIN
pub fn busyNote(p: []const u8, buf: []u8) []const u8
pub fn load(p: []const u8, comptime onMsg: fn ([]const u8, Rec) void) !usize   // error.Busy when locked by another awl
pub const Entry = struct { name[64], name_n, first[96], first_n; pub fn file(), prompt(), age(out) };
pub fn list(cwd: []const u8, out: []Entry) []Entry        // sessions started in cwd, newest first
pub fn pathOf(e: *const Entry, out: []u8) ?[]const u8
pub fn loadHistory(out: *Buf) void                        // newest 256 KiB of <state>/awl/history, NUL-terminated entries
pub fn appendHistory(entry: []const u8) void              // O_APPEND one write of entry+"\0", mode 0600
pub fn close() void
pub fn latest(out: []u8) ?[]const u8                      // newest *.jsonl by name (bytewise max)
```

### Private helpers
`dir`, `notSaved`, `open_` (resets lines/lost/torn, `viewReset`, `newFile`, `flock(LOCK_EX|LOCK_NB)` on the
session fd, append meta, `agents.begin()`), `baseName`, `firstLine`, `fromList`, `field`, `isTodo`,
`viewReset`, `pruneViews` (unlink `view-<pid>.txt` whose pid is dead: `kill(pid,0) == ESRCH`), `viewAdd`,
`totalArgs`, `callLine`, `defuse`, `Parser` (see below), `flockOn`, `lockPid`, `slurp`, `ago`, `describe`,
`unescape`, `historyPath`.

### File formats (byte-for-byte; docs/embedding.md documents them for embedders, tests parse them)
- Meta line: `{"awl":"<version>","model":<json string>,"cwd":<json string>}`; variants insert
  `,"parent":<json string>` (subagent) or `,"from":[<names>...]` (rewind copy) immediately BEFORE `,"cwd":`.
  `cwd` is always last: `describe`, `log --here`, `isChild` match on the line's END (`,"cwd":"..."}`) and on
  `"\",\"cwd\":"`. `<version>` comes from `@import("build_options").version` (build-time constant).
- Record: `{"awl":"<kind>","t":"YYYY-MM-DDTHH:MM:SS.mmmZ"` + `,"key":value`... + `}`; flat (log.Rec depends on
  it). Redacted with `redact.scan` when `redact.on`. Kinds written elsewhere (agent.zig/tools.zig): start,
  prompt, request, tool, approval, mode, network, model, context, end.
- Ordering contract: a `prompt` record directly precedes its user message, `request` precedes the assistant
  message, `tool` precedes the tool result. `restartCopy` and `load` rely on it (`{"awl":"prompt",` ...
  `,"by":"awl"}` exact prefix/suffix tests).
- View file: per message a header line `{"n":<line>,"role":<json>[,"call":<json of "name args" cut to 320 bytes>]}`
  then the text as is (a body line starting with `{"n":` gets one leading space - `defuse`), a final "\n" if
  missing, then for an assistant one line per call: `→ <name> <args with \n,\r -> space>`. `Rec.at` = first body
  line (1-based: `view_lines + 2`), `Rec.len` = number of body lines. Reasoning is not written.
- History: `<state>/awl/history` (sibling of `sessions`), entries terminated by a 0 byte.

### append semantics (durability contract)
One `writev` of `{json, "\n"}`. errno -> `notSaved()` and the line is NOT counted. Short write -> finish with
`writeAll`; if that fails set `torn` (next append first writes "\n") and `notSaved()`; the line IS counted.
Blood: needs a raw `writev` or a single `write` of a concatenated buffer (one syscall so concurrent/crashing
writers never glue two lines; concatenating into one buffer and one `write` is equivalent).

### Parser (resume repair; unit-tested in detail)
Tracks at most 16 calls of the last assistant message: Wyhash64 of each id (any 64-bit hash is fine,
in-memory only), the 320-byte "name args" summary, `answered[]`, and for each call an "owed" synthetic result
`{"role":"tool","tool_call_id":<json id>,"content":"<no_result>"}`. Rules:
- `msg(line)`: null for lines not starting with `{`, starting with `{"awl"`, or failing JSON parse.
- A non-tool message first makes unanswered calls' owed results "due" (`owe()`), a tool message clears due.
- An assistant with > 16 calls sets `wide` (nothing tracked beyond 16, nothing owed, results never orphan).
- A tool message answers the FIRST unanswered call with the same id hash (two calls sharing an id get one
  result each); if none: `orphan = !wide`.
- `load` emits due lines through `onMsg(d, .{})` BEFORE the message that follows (counted in `filled`), skips
  orphans from the request (`dropped`) but still writes them to the view, and after the last line calls
  `owe()` once more.
`load` also: takes the write lock first (`error.Busy`), reads at most 1 GiB (`cut`), redacts in memory,
strips ONE trailing newline, numbers every line (non-message lines keep their numbers), sets `Rec.awl` when
the previous line is a prompt record `by awl`, marks `torn` if the file does not end in "\n", calls
`agents.begin()` and `on_start("new" if count == 0 else "resume")`. Returns the number of messages delivered.
`onMsg` is `comptime` (a function known at compile time; agent.zig passes its history appender).

### Messages (exact)
`busyNote`: `that session is in use by another awl, or by a process one left (fuser -v {p} names it); wait for it
to finish, or start a new session` / `that session is in use by another awl (pid {d}, awl -p); wait for it to
finish, or start a new session` / `that session is locked by a process left by awl pid {d}, which is no longer
running; it is free once that process ends (fuser -v {p} names it)`. Ages: `just now`, `{d} min ago`, `{d} h ago`,
`{d} d ago`.

### Imports
`redact` (`on`, `scan`), `sys` (getenv, open, close, read, readFile, writeAll, z, wallSec, exists, check, fd_t,
envp in tests), `buf` (Buf, `str`), `jint.Str`, `build_options.version`; lazy: `agents.begin()`, `agents.end()`,
`agents.promptBody(line)`, `agents.cutUtf8(s, max)`. Essential direction: everything -> session; session ->
agents is a callback-shaped edge (begin/end hooks when a session file opens/closes) - make them registered
hooks like `on_start` in the port.

### OS facilities
mkdirat(0700), open flags as above, flock (EX|NB on own file; SH|NB probe; SH|NB on the directory to learn the
device id), writev, lseek, pread, ftruncate, unlink/unlinkat, getdents64, kill(pid, 0), statx (SIZE, INO),
getpid, `/proc/locks` parsing (`N: FLOCK  ADVISORY  WRITE <pid> <maj>:<min>:<ino> 0 EOF`), `/proc/<pid>` existence.
Env: `XDG_STATE_HOME`, `HOME`; `AWL_CTX_MODE` (indirectly: sets `view_on`), `AWL_REDACT` (indirectly).

### Zig techniques
Custom `jsonParse` hooks (`Content`, `Str`) with `source.peekNextTokenType()` and `std.json.innerParse`;
anonymous nested struct types with defaults in `Json`; `comptime onMsg` parameter; `errdefer` closing `wfd`;
`for ... else` (loop-else) in Parser.msg; function-local static struct; `std.time.epoch` calendar helpers
(use the same civil-from-days as log.zig); `@constCast` writing through `path`; fixed arrays `[16][320]u8`.
In Blood (UNVERIFIED): derive `std.Json` cannot express "string OR array of parts" for `content` nor lenient
unknown fields unless the derive supports them - plan on a hand parser with `std.json.Cursor` or a small
custom tokenizer shared with log.zig and agent.zig ("one parser in the binary").

### Tests (13)
slurp over a pipe (fits / cut); `ago`; stamp + records skipped by Parser; defuse; callLine UTF-8 cut; Parser
basics (meta, torn, calls, tool result names its call); long ids differing past 64 bytes; Content parts;
flockOn table parsing; lockPid on a real file; resume owed results; orphan results, shared ids, >16 calls;
isChild across relative paths, two rewinds and /new (uses XDG_STATE_HOME override through `sys.envp`).

### Size / risk
~700 lines Blood + ~300 tests. Risk medium-high: flock and /proc/locks, exact single-write appends,
getdents; JSON leniency. Everything else in the cluster depends on it - port early.

---------------------------------------------------------------------------------------------------

## 5. agents.zig (1413 lines, 14 tests)

### Purpose
Presence and background agents. Every running awl (TUI, `--bg` background agent, `--sub` subagent) keeps a
status file `<session>.live` next to its session and holds an exclusive flock on it while alive (a reader that
can take a shared lock knows the owner is dead - no pid is trusted). Also: spawning detached background
agents, their sidecar protocol (`.inbox`, `.inbox.taking`, `.answer`, `.title`, `.log`), desktop
notifications, readers for the dashboard/status line (`scan`, `poll`, `readLive`, `finalOf`), building a
child's environment, and the small flat-JSON helpers (`field`, `num`, `unquote`, `cutUtf8`) used all over awl.

### Globals
| name | role |
|---|---|
| `pub var enabled = false` | set by main for TUI and --bg (not plain -p) |
| `pub var kind: Kind = .tui`, `pub var state: State = .idle` | this process |
| `live_fd`, `live_path_b[600]`, `live_path` | own .live file (locked) |
| `cur_step`, `doing_b[160]`, `now_doing`, `ask_mem = Buf(64<<20)`, `now_ask`, `since`, `run_t0`, `tok_in`, `tok_out`, `wrote` | what the status file says |
| `inbox_mem = Buf(4<<20)` | bgSteer's result buffer (returned slice points into it until the next call) |
| `pub var focus: Focus = .unknown` | terminal focus of this TUI |
| `seen_names[256][72]`, `seen_len`, `seen_state`, `seen_n`, `baselined` | poll()'s memory of bg agents' states |
| `pub const quiet_min = 10`, `pub const title_head = 4096` | |

### Public API
```zig
pub const Kind = enum { tui, bg, sub };
pub const State = enum { idle, running, waiting, done, failed, stopped, timed_out };
pub fn sidecar(path: []const u8, ext: []const u8, buf: []u8) []const u8   // path minus ".jsonl" + ext
pub fn begin() void          // session opened: create+lock .live; --bg: dup2 <session>.log onto fds 1 and 2; set(idle|running)
pub fn end() void            // unlink .live unless bg; close (releases lock)
pub fn set(s: State) void
pub fn tokens(input: u64, output_: u64) void
pub fn progress(n: usize) void                 // step n, doing "thinking"
pub fn activity(name: []const u8, summary: []const u8) void   // "name summary" cut to 160 bytes, UTF-8 safe
pub fn beat() void                             // non-TUI: rewrite at most every 2 s
pub const ChildEnv = struct { env: [1024]?[*:0]const u8, mb[300], ob[32], eb[64], db[40], tb[48], ub[4200], kb[8200], cb[4200], gb[230] };
pub const Server = struct { url: ?[]const u8 = null, key: ?[]const u8 = null, key_cmd: ?[]const u8 = null };
pub fn childEnv(c: *ChildEnv, model: []const u8, mode: []const u8, sub: bool) ?[*:null]const ?[*:0]const u8
pub fn childEnvAt(c: *ChildEnv, model, mode, sub: bool, srv: ?Server) ?[*:null]const ?[*:0]const u8
pub fn spawn(prompt: []const u8, resume_path: ?[]const u8, model: []const u8, mode: []const u8) bool
pub fn watchDir(dir: []const u8, mask: u32) sys.fd_t      // inotify fd or -1
pub fn drainWatch(fd: sys.fd_t) bool                      // true if IN_Q_OVERFLOW seen
pub fn bgAsk() tools.Answer                               // --bg approval: wait for <session>.answer
pub fn bgSteer() ?[]const u8                              // --bg: take the inbox
pub fn notifyMinSecs() ?u32                               // AWL_NOTIFY: "off" -> null, number, default 15
pub fn desktop(title: [*:0]const u8, body: []const u8) void   // notify-send -a awl TITLE BODY, double-forked
pub fn cutUtf8(s: []const u8, max: usize) []const u8
pub fn askLine(buf: []u8) []const u8                      // "<reason>: <tool> <text…>" from tools.ask_*
pub const Focus = enum { unknown, in, out }; pub var focus; pub fn setFocused(f: bool) void; pub fn setFocus(v: Focus) void
pub fn bgEnded(s: State) void
pub const Info = struct { alive, kind, state, pid: i32, step: u32, since: i64, at: i64, secs: u32, changed: u32, tin: u64, tout: u64,
    focused: bool, doing_b[160], doing_n, ask_b[400], ask_n; pub fn doing(), question(), elapsed() u32, quiet() u32, active() bool };
pub fn readLive(jsonl: []const u8, out: *Info) bool
pub fn readQuestion(jsonl: []const u8, out: *Buf) []const u8
pub fn num(j: []const u8, key: []const u8) i64            // integer after `"key":` (0 if missing)
pub fn field(j: []const u8, key: []const u8, out: []u8) []const u8   // string after `"key":` decoded, cut to out
pub fn unquote(s: []const u8, out: []u8) []const u8       // JSON string body decoder
pub fn titleOf(jsonl: []const u8, out: []u8, scratch: []u8) []const u8
pub fn promptBody(line: []const u8) ?[]const u8
pub fn userText(m: []const u8, out: []u8) []const u8
pub fn firstPrompt(text: []const u8, out: []u8) []const u8
pub const Row = struct { name_b[72], title_b[160], cwd_b[300], model_b[80], parent_b[72], mtime: i64, size: u64, has_live: bool, live: Info, final: Final;
    pub fn name(), title(), cwd(), model(), parent(), path(buf), refreshLive() };
pub const Final = struct { state: State = .idle, ms: u64 = 0, why_b[300], why_n; pub fn why() };
pub fn finalOf(jsonl: []const u8, started: bool) Final
pub fn scan(cwd: ?[]const u8, out: []Row) []Row
pub const Summary = struct { running: usize = 0, waiting: usize = 0 };
pub const Event = struct { name_b[72], name_n, state: State };
pub fn poll(events_: ?[]Event, each: ?*const fn (jsonl: []const u8, info: *const Info) void) struct { sum: Summary, events: []Event }
pub fn runStart() i64
pub fn shownState(i: *const Info) State        // bg + not alive + running/waiting/idle => failed
pub fn putSidecar(jsonl, ext, text) bool       // write <p>.tmp then rename; empty text unlinks
pub fn sendInbox(jsonl: []const u8, text: []const u8) bool
pub fn remove(jsonl: []const u8) void          // unlink .title .live .log .inbox .inbox.taking .answer and the .jsonl
pub fn busyElsewhere(jsonl: []const u8) ?Info
```

### Wire formats (exact)
- `.live` (rewritten with `pwrite(...,0)` then `ftruncate(len)`; ONE line):
  `{"pid":%d,"kind":"tui|bg|sub","state":"<State tag>","step":%d,"since":%d,"at":%d,"secs":%d,"changed":%d,"tin":%d,"tout":%d,"focused":0|1,"doing":<json>,"ask":<json>}\n`
  `changed` = `tools.files_changed.n`; `focused` = 1 only for a TUI with focus `.in`; `secs` = wall - run_t0.
  Readers require >= 10 bytes starting with `{`; `readQuestion` requires the file to end with `"}\n` (else it is
  mid-write) - the "ask" field being LAST and the pwrite-then-truncate order are what make a concurrent read
  whole (a unit test forks a writer and reads 20000 times).
- `.answer`: first byte `y` => yes, `a` => always (or yes when `tools.asking_once`), anything else/empty => no.
  Written by the dashboard through `putSidecar` (tmp + rename so the agent never reads an empty file).
- `.inbox`: messages appended as `text + "\n\n"` under flock; the agent renames it to `.inbox.taking` (unless a
  previous `.taking` still exists), locks, reads all, unlinks, returns the text trimmed of " \n". A sender that
  finds `st_nlink == 0` after locking reopens and retries (up to 8 times). `inboxLock`: 50 tries x 5 ms.
- `.title`: user-given name (trimmed, redacted, cut). `.log`: a bg agent's stdout+stderr (O_APPEND).
- bg agent argv: `awl --bg -p <prompt> [-r <session>] [--trust]` exec'd as `/proc/self/exe`, after
  fork + setsid + fork (middle child exits, parent waits for it), stdio on /dev/null, signals unblocked.
- Subagent argv is built in tools.zig (`awl --sub -r FILE ...`), with `childEnv(..., sub = true)`.
- `childEnvAt` output order (pinned by 2 unit tests): the parent's environment in order minus filtered
  variables, then `AWL_MODEL=`, `AWL_MODE=`, [`AWL_URL=`], [`AWL_REASONING=`], [`AWL_NETWORK=off` if sub],
  [`AWL_KEY=`], [`AWL_KEY_CMD=`], [`AWL_AGY_MODEL=` from agy.childEnv], [`AWL_DEADLINE=@<wall secs>` if sub and
  agent.stopWall()], [`AWL_BUDGET_TOKENS=<n>` if sub and agent.budget_tokens > 0]. Filtered from the parent:
  always `AWL_MODEL=`, `AWL_MODE=`, `AWL_FULL=`; `AWL_URL=` when srv.url; `AWL_REASONING=` when an effort is
  passed; `AWL_AGY_MODEL=` when agy has one; `AWL_NETWORK=`, `AWL_BUDGET_TOKENS=` when sub; `AWL_KEY=`,
  `AWL_KEY_CMD=`, `AWL_AUTH=`, `AWL_CTX=` when srv.url (another server); `AWL_KEY=`/`AWL_KEY_CMD=` when
  replaced; `AWL_DEADLINE=` when replaced. With `srv != null` NO effort is passed. Max 1024 entries.
- Notifications: `notify-send -a awl <title> <one line, <= 299 bytes, "…" when cut>` (resolved with
  `sys.systemTool`, env from `sys.childEnvp`). Titles/bodies: `awl agent asks` /
  `“{task}” wants to {askLine} · answer with ← in awl`; `awl agent finished` / `“{task}” is done · ← in awl to see it`;
  `awl agent failed` / `“{task}” failed · ← in awl to see it`. Suppressed when any live TUI has focus, when
  AWL_NOTIFY=off, and (for ended) when the run was shorter than AWL_NOTIFY seconds (default 15).
- `bgAsk` question text: `"{ask_reason}: {ask_tool} {ask_text}"`.

### JSON helpers (exact semantics; many callers)
- `value(j,key)`: FIRST occurrence of `"key":` anywhere in the text (substring search, key <= 37 bytes), then
  skip spaces/tabs/newlines. Not structure-aware: `"key":` inside an earlier string value would match.
- `num`: optional `-` and digits; 0 on anything else.
- `field`: value must start with `"`; `unquote` decodes `\n \t \r`, `\uXXXX` (4 hex; surrogates -> U+FFFD;
  bad hex -> `?`; NO surrogate-pair joining), any other escaped char as itself (`\" \\ \/`; note `\b`, `\f`
  become the letters b, f); stops at an unescaped `"` or when `out` is full; then drops a partial UTF-8
  character at the cut.
- `promptBody`: only lines starting EXACTLY with `{"role":"user","content":"` or
  `{"role":"user","content":[{"type":"text","text":"` (awl's own serialisation; agent.zig must keep emitting
  user messages with these exact prefixes).
- `firstPrompt`: skips a leading `[note]\n\n` (searching the ESCAPED text for `]\\n\\n`), decodes up to 1024
  bytes, redacts, cuts to `out`, turns \n \t \r into spaces, trims spaces.
- `finalOf`: reads the last 12 KiB, takes the last line; not an `{"awl":"end"` record => `.failed` if
  `started` else `.idle`; outcome done -> done; deadline -> timed_out; cancelled -> timed_out if
  `ms + 2000 >= tools.sub_ms` else stopped; otherwise timed_out if the error contains `(AWL_TIMEOUT)` else
  failed; `max_steps` with no error gets why = `it reached its step limit (AWL_MAX_STEPS)`.

### Imports
`sys` (open/close/read/readFile/writeAll/exists/z/check/nowNs/wallSec/getenv/envp/childEnvp/systemTool/
unblockAll/sigfd/drainSignals/fd_t), `redact` (on, scan), `session` (path, dirPath; tests: setMeta, create,
append, close, newChild, start_meta), `tools` (`files_changed.n`, `Answer` enum {yes, always, no, cancel,...},
`asking_once`, `ask_reason`, `ask_tool`, `ask_text`, `sub_ms`), `buf`; lazy: `agent.effort`, `agent.stopWall()`,
`agent.budget_tokens`, `agy.childEnv(&buf)`, `agy.setModel` (test), `skills.project_trusted`,
`selcopy.resumed()`, `selcopy.discard()`.
Cycles: session <-> agents (begin/end hooks), tools <-> agents, agent <-> agents. Essential: agents needs
session.path and tools' ask state; the others can be hooks/parameters.

### OS facilities
flock (EX|NB, SH|NB, UN, blocking EX in tests), nanosleep, open/pwrite/ftruncate/pread/lseek(SEEK_END),
unlinkat, renameat, dup2, fork (double fork), setsid, execve("/proc/self/exe"), wait4, exit, inotify_init1
(IN_CLOEXEC|IN_NONBLOCK) + inotify_add_watch (IN_CLOSE_WRITE|IN_MOVED_TO|IN_ONLYDIR|IN_DONT_FOLLOW) + reading
`inotify_event` records, poll on {signalfd, inotify}, getdents64, statx (NLINK, SIZE, MTIME), getpid.
Env: `AWL_NOTIFY`; writes AWL_MODEL, AWL_MODE, AWL_URL, AWL_KEY, AWL_KEY_CMD, AWL_REASONING, AWL_NETWORK,
AWL_AGY_MODEL, AWL_DEADLINE, AWL_BUDGET_TOKENS for children; filters AWL_FULL, AWL_AUTH, AWL_CTX.
Programs: `notify-send`; itself via `/proc/self/exe`.

### Zig techniques
Null-terminated env/argv arrays built in a caller-owned struct of fixed buffers (`ChildEnv`); `inline for`
over a tuple in a test; `std.meta.stringToEnum`; `@tagName`; pointer arithmetic in `withheld` (offset of a
slice inside a buffer); anonymous struct return from `poll`; `std.math.lossyCast`; reinterpretation of a Buf as
`[][]const u8` in `scan` (use a Vec<str> and sort descending); fork in unit tests.

### Tests (14)
oneLine/cutUtf8; titleOf from a real file with start/prompt records; unquote+fields; title redaction (whole
and cut key); finalOf redaction; finalOf states (9 cases); inbox race (sender opened before take); leftover
`.taking` + held lock timing (< 1 s); userText; childEnv with agy model (3 cases); childEnvAt advisor (2
cases); status file read while written (fork); a reader's shared lock does not keep the owner out / an
exclusive holder does; subagent rows in `scan` and `readRowLive`.

### Size / risk
~800 lines Blood + ~350 tests. Risk HIGH for the process parts (double fork, setsid, exec self, inotify,
flock, signalfd poll); low for the JSON/text helpers. Port the helpers (`cutUtf8`, `unquote`, `field`, `num`,
`promptBody`, `firstPrompt`, `sidecar`) first as a leaf module: session, log, tools, agent, dash all use them.

---------------------------------------------------------------------------------------------------

## 6. tools.zig (5266 lines, 65 tests)

### Purpose
Everything the model can do: the tool schema sent to the model, argument parsing and dispatch (`run`), the
permission ladder (modes, approvals, session command prefixes, guarded files), the tools themselves (read,
write, edit, bash, todo, fetch, agent, advisor, agy, quota, MCP passthrough), process spawning with output
capture/limits/timeouts, background jobs, subagents (child awl processes), and the result wording that
session records, `awl log` and the test suites depend on. It is the largest and most OS-heavy module.

(Section 6 is written in parts A-D following the file's order.)

### 6.A  Modes, approvals, verdict, prefixes, schema, dispatch (lines 1-880)

#### Globals
| name | role |
|---|---|
| `pub const Mode = enum { ask, edits, auto, full, plan }`, `pub var mode: Mode = .auto` | permission mode; tag = AWL_MODE value and what records say |
| `pub const Answer = enum { yes, no, always, cancel }`, `pub var ask: ?*const fn () Answer = null` | the TUI's (or bg agent's) question callback; null = nobody to ask (-p) |
| `pub const Status = enum { ok, failed, timeout, background, interrupted, refused, declined, invalid, unknown, skipped, cut }` | `tool` record status |
| `pub const By = enum { none, user, mode, prefix, env, no_terminal, sandbox, awl }` | who decided |
| `pub var verdict: struct { status: ?Status = null, by: By = .none, network: bool = false, early_ms: ?u64 = null }` | set per call; agent.zig writes the `tool` record from it |
| `pub var net_by_user = false` | /network on was typed |
| `pub var ask_reason, ask_why, ask_tool, ask_text, ask_command: []const u8` | what the pending question is about (TUI and agents.bgAsk read them) |
| `prefixes[16][64]`, `prefix_len[16]`, `n_prefixes` | session-allowed command prefixes |
| `const offered` | comma-separated list of prefixes that may be offered (source line 193, copy verbatim) |
| `pub const out_cap = 64 * 1024` | cap of one tool result |
| `pub var have_fd`, `const fd_path = "/usr/bin/fd"` | @file picker uses fd |
| `var t0_ns: i128` | wall clock at start (`detect`) for `changedHere` |
| `schema_core`, `schema_todo`, `schema_agent`, `schema_agy`, `schema_quota`, `schema_advisor_a/_b` | the tools' JSON schema text (lines 408-435) - BYTE-FOR-BYTE: it is part of every request (prompt cache) and tests compare requests |
| `with_todo = !build_options.no_todo` | build flag |
| `then_at` (comptime) | index in schema_core where plan.zig's `schema_then` is spliced: just before `},"required":["command"]` of the bash entry |
| `pub var subagent = false` | this awl is `--sub` |
| `pub const Advisor = struct { model: ?[]const u8, server: agents.Server, cmd: ?[]const u8, max: usize = 3, used: usize = 0, off: bool = false }`, `pub var advisor` | AWL_ADVISOR* |
| `pub const advisor_hint` | system prompt line (line 495, verbatim) |
| `arg_region = Buf(512<<20)`, `arg_fba` | per-call scratch arena for parsed arguments (reset after each call) |
| `pub const Result = struct { ok: bool, open_items: ?usize = null, summary: [160]u8, summary_n: usize = 0 }` | what `run` returns |
| `pub var own_at: usize`, `pub var said_to: ?usize` | offsets in `out`: where the command's own output starts (after job notices) / where text already shown to the user ends |
| `var changes_at: ?usize` | where the AWL_CHANGES note starts |

#### Public functions
```zig
pub fn modeName(m: Mode) []const u8      // "Supervised", "Auto-accept edits", "Auto", "Full access", "Plan"
pub fn modeDesc(m: Mode) []const u8      // lines 44-52 verbatim
pub fn parseMode(s: []const u8) ?Mode    // tag (case-insensitive) or name with '-' accepted for ' '
pub fn setMode(m: Mode, by: []const u8) void     // writes record  ,"mode":"<tag>","by":"<by>"
pub fn setNetwork(on: bool) usize                // /network; stops the sandbox; record ,"network":"on|off","by":"user"; returns running jobs
pub fn commandPrefix(cmd: []const u8) []const u8 // first word (+ second for git cargo npm pnpm yarn bun go zig docker podman kubectl uv pip mise mix gh dotnet mvn gradle deno swift systemctl just when it is [a-z_-]+)
pub fn sessionPrefix(cmd: []const u8) []const u8 // the offered prefix or "" (see rules)
pub fn allowPrefix(p: []const u8) void; pub fn endPrefixes() void
pub fn userShell(cmd: [:0]const u8, out: *Buf) error{Cancel}!bool   // "!cmd": /bin/bash -c, 600 s, no sandbox
pub fn ownGit(cmd: [:0]const u8, out: *Buf) error{Cancel}!bool      // awl's own git commands, sandboxed read-only
pub fn listFiles(out: *Buf) bool          // /usr/bin/fd --type f --color never --max-results 20000 (5 s)
pub fn undoLast(out: *Buf) usize          // guard_ok=true; reads.begin(); undo.undo(&write, out); reads.check(null)
pub fn undoFrom(from: u32, out: *Buf) usize
pub fn detect() void
pub fn changedHere(path: []const u8) bool
pub fn schema(out: *Buf) void             // core [+then] + agent + agy + quota + advisor ("<a> {max}<b>")
pub fn advisorCommand(arg: []const u8, out: *Buf) void
pub fn advisorOn() bool                   // !subagent and max > 0 and (model or cmd)
pub fn run(name: []const u8, args: []const u8, out: *Buf) error{Cancel}!Result
```
Messages of `advisorCommand` (exact): `advisor: none. Start awl with AWL_ADVISOR=MODEL (and AWL_ADVISOR_URL for
another server) or AWL_ADVISOR_CMD; see docs/advisor.md`, `advisor: that model name is too long`,
`advisor: command \`{s}\`` / `advisor: {model} at {url or "this server"}` + ` · off (/advisor on)` or
` · {d} of {d} calls left for this prompt (/advisor MODEL, off)`.

#### sessionPrefix rules
"" if cmd contains any of `;&|\`<>\n\r` or `$(`, `${`, `$[`; p = commandPrefix; "" for rg with `--pre` or
`--hostname-bin`, for `git ...` with `--ou` (hasOption ignores `" ' \` characters while matching, restarts on
mismatch with the special case "n == 2 and c == '-' -> 1"); else p if p is in `offered`. Two table-driven
unit tests (lines 242-289) list accepted and refused commands - port them.

#### gate(name, changes_files, text, out) error{Cancel}!bool  (private; the heart of approvals)
1. `verdict.by = .mode` if none yet.
2. plan + file change: out = `Plan mode: files are read-only. Investigate with read and bash, then describe the
   change you propose; the user will switch modes to let you make it.`; refuse(.mode).
3. If the mode does not ask (`modeAsks`: ask -> always; edits, plan -> only commands; auto, full -> never) or
   (file change and `guard_ok`): allowed.
4. No `ask` callback: plan -> allowed (commands run read-only); else out =
   `not {written|run}: {mode tag} mode needs the user's yes for this {name} call and there is no terminal to ask
   in (awl -p). The user can run with AWL_MODE=auto to allow it.`; refuse(.no_terminal).
5. Command whose `sessionPrefix(ask_command)` was allowed: by = .prefix, allowed.
6. `ask_reason = "change a file" | "run a command"`; `askFor(f, "file"|"command", name, text)`:
   yes -> true; always -> if mode is ask/edits `setMode(.auto, "approval")`, true; no -> out =
   `The user declined this {name} call. Ask what they want, or try another way.`, refuse(.user), false;
   cancel -> out = `[interrupted by user]`, `error.Cancel`.
`askFor` writes the approval record: `,"ms":{d},"for":"{what}","answer":"{prefix|stop|yes|no|always}","by":"user"`
[+ `,"prefix":<json>` when the callback added a prefix (detected by `n_prefixes` growing)]. cancel sets
`verdict.status = .skipped`. `refuse(by)`: status = declined when by == user else refused.

#### run / runTool
`run`: `reads.begin()`; `runTool`; on error `reads.check(&.{reads.words(args)})` and rethrow; set `said_to` if
unset; for tools other than read/write/edit/todo call `reads.check(&.{ words(args) or "" if the command went to
the background, the AWL_CHANGES note text })`; `reads.note(out, name, ok)` except for todo.
`runTool` prologue: `verdict = .{}`, `guard_ok = false`, `summary.ran = .not_run`, `reapJobs(out, true)` (finished
background jobs' notices come FIRST in out), `sweepGuarded(out,false)`, `own_at = out.len`, `notes` reset,
`said_to = null`; epilogue (defer): `sweepGuarded(out,false)`, `argFree()`.
Arguments: for read/write/edit/bash the raw JSON is first passed through `aliased(args, a)` (other harnesses'
key names -> awl's, see part D). Parsed with std.json into ad-hoc structs with `ignore_unknown_fields`; integers
use `jint.Int(T)` (accepts numbers written as strings/floats - see jint.zig), strings `jint.Str`. A parse
failure -> `badArgs(out, name, args, &r)` (part D).
Per tool (summary line shown via `sum` -> `ui.tool(name, short)`; `r.summary` is at most 160 bytes, "\n" -> " "):
- read `{path, offset?, limit?}`: summary `{path}`; `read(path, offset or 1, limit, out, true)`; ok -> `files_read.note(path)`.
- write `{path, content}`: summary `{path} ({n} lines)` (n = count("\n") + 1 if content does not end in "\n" and
  is non-empty); order: `outside(path)` -> map old file (not in oneshot) -> `ui.diff(path, old, content, true)` if
  `showsBefore(path)` -> `guarded()` -> `gate()` -> `save(path)` (undo.snapshot; note `{path} is too large for
  /undo; the change goes ahead`) -> `write(path, &.{content}, out)` -> `files_changed.note` -> `ui.diff(..., false)`
  -> out `wrote {d} bytes to {path}`.
- edit `{path, old_string?, new_string?, old?, new?, replace_all=false, edits?: [{old_string?,new_string?,old?,new?}]}`:
  up to `max_edits` pairs (`too many edits in one call (max {d}); split them`); none -> badArgs; replace_all with
  exactly one pair: summary `{path} (all)` -> preview -> guarded -> gate -> save -> `replaceAll`; else summary
  `{path}` or `{path} ({n} changes)` -> preview -> guarded -> gate -> save -> `editFile`.
- todo `{items: [{text, status="pending"}]}`: summary `{done}/{total} done` (done counts "done" and "skip");
  `todo(items, out)`; `open_items = total - done`.
- bash `{command, timeout?, background=false, network=false}`: summary `{command}` or `&{command}`. Checks in
  order: network && sandbox.no_net -> `not run: AWL_NETWORK=off: commands cannot use the network in this
  session, and nobody can approve it. Do without it: use what is installed and in the project.` (env);
  `online = network and sandbox.on and (!sandbox.net or (mode == .plan and net_by_user))`; online+background ->
  `not run: a command with network cannot run in the background; run it in the foreground` (awl); online ->
  `networkApproved`; else `gate` with `ask_command = command`; subagent without sandbox -> `not run: a subagent
  runs commands only in the OS sandbox, which is off (AWL_SANDBOX=off). Use read.` (env); `sandboxReady(out)`;
  `ro = mode == .plan and sandbox.on`; ro+background -> `not run: in plan mode a command runs with the project
  read-only and cannot stay in the background; run it in the foreground` (mode). Then: `track = !ro and
  !ui.oneshot` -> `undo.shellBefore()`; else if `note = undo.changes_on and !ro and !background` ->
  `undo.noteSnap()`; background -> `startJob(cmd, out)`. Foreground: argv `/bin/bash -c <cmd>`; `net_once =
  online`, `ro_once = ro`; timeout ms = min(asked (default 120 s), max(agent.timeLeftMs(), 1000));
  `spawn(&av, t_ms, out, .bash, true, null)`; if the deadline shortened it and it timed out/backgrounded:
  `\n[awl: that timeout was the time this run has left (AWL_DEADLINE), less a reserve for its final report]`;
  guarded sweep (+ `guardedHint` for git commands); online -> `\n[ran with network, allowed by full access mode]`
  or `\n[ran with network, approved by the user for this command only]`; `undo.shellAfter()` (also on Cancel via
  defer); AWL_CHANGES note via `undo.appendChanges(out, &before, &after, &hadRead)`.
- agent `{prompt?, session?, background=false, stop?}` (not in a subagent): stop -> summary `stop {id}`,
  `stopBg`; summary `{prompt}`/`&{prompt}`; `agentInvalid` (status invalid); gate(name,false,prompt);
  `takeSub(args) orelse startSub(args, prompt, session, out, false, 1)`; background -> `keepBg`; else
  `spawn(&.{null}, sub_ms, out, .agent, false, &s)` then `endSub(&s, out)`; `verdict.early_ms` when it was
  started earlier by `startAgents`.
- advisor `{question, files?, session?}` (when advisorOn): empty question -> `not run: the question is empty; put
  the goal, what you did and what you are unsure of in it`; off -> `not run: the user turned the advisor off for
  now (/advisor off). Decide with what you have.`; used up -> `not run: the advisor has answered {d} times for
  this prompt, the most it may (AWL_ADVISOR_MAX). Decide with what you have.` (all status invalid); builds the
  prompt (`advisorPrompt`), `advisor.used += 1`, startSub(adv = true), spawn, endSub; on failure with a command
  advisor appends `\n[AWL_ADVISOR_CMD stderr]\n<first 4096 bytes>`; strips trailing newlines; appends
  `\n[advisor: {d} of {d} calls left for this prompt]`.
- agy `{prompt, conversation?, model?}` (not subagent, agy found): summary `{model}: {prompt}`; messages at lines
  805-826 (verbatim); gate with the shown text `model: prompt`; `agy.argv(...)`, `runAgy`.
- quota `{window?}` ("24h","7d","30d", default 7d): `not run: window is 24h, 7d or 30d`; `quota.panel(w, out)`.
- fetch `{url}`: no_net -> `not run: AWL_NETWORK=off: nothing in this session can use the network, and nobody can
  approve it.`; sandbox on and net off -> `networkApproved`, `verdict.network = true`; else gate(command);
  `any_site = if (sandbox.on and !sandbox.net) mode == .full else !modeAsks(false)`; `fetch(url, out, any_site)`.
- MCP: `mcp.tool(name)` -> summary = args; `mcpApproved`; `sandbox.acting()`; `mcp.call(i, args, out)`.
- else: `unknown tool: {name}` + (grep/find: `. Search with bash instead: grep -rn, rg or find.` | `toolList`)
  + agy hint + MCP hint (` MCP tools are offered only when their server started; {why}.`); summary `?`;
  status unknown. `toolList` variants: `. The tools are read, write, edit, bash, fetch` + `, todo, agent and
  advisor.` | `, agent and advisor.` | ` and todo.` | `, todo and agent.` | `.` | ` and agent.`.

### 6.B  agy, subagents, background agents (lines 880-1500)

#### Globals
`agy_err_fd` (memfd for agy's stderr), `last_exit: u32` (exit status of the last spawn), `agy_out = Buf(16<<20)`,
`pub const sub_ms = 30*60*1000`, `Sub = struct { args: []const u8, pid, fd: i32 (read end of its stdout pipe),
from: u64 (session size before), t0: u64, file_b[512], file_n, err: i32 = -1, share: u64 = 0 }`,
`subs[16]`/`subs_n` (started by `startAgents`, not yet waited for), `sub_now: ?*const Sub`,
`Bg = struct { sub: Sub, id: usize = 0, what[60], what_n }`, `bg[8]`.

#### Public
```zig
pub fn agyInfo(out: *Buf) void       // /agy
pub fn agyModel(arg: []const u8, out: *Buf) void   // /agy model [NAME|none|default]
pub const Child = struct { path: []const u8, pid: linux.pid_t, t0: u64 };
pub fn children(out: []Child) []Child               // running subagents ordered by start
pub fn isTool(name: []const u8) bool
pub fn agentRun(calls: anytype) usize               // number of leading calls named "agent" (calls[i].name.get())
pub fn startAgents(rest: anytype) void              // start >= 2 consecutive agent calls at once when no question is needed
pub fn stopAgents() void
```
`calls: anytype` is agent.zig's slice of call structs with `.name.get()` and `.args.items()`: in Blood use a
trait or pass `Vec<(str, str)>`.

#### startSub (private; exact protocol)
- Session file: the given `sess` (validated by `session.isChild`) or `session.newChild(parent = session.path)`;
  failure -> `not run: the subagent's session file could not be made (set HOME or XDG_STATE_HOME)`.
- Busy (file flock held, or same file already among `subs`/`bg`) -> `not run: that subagent is answering another
  call; ask it again once that result is back`.
- Prompt goes into `memfd_create("awl-prompt", MFD_CLOEXEC)` (written, lseek 0) which becomes the child's stdin;
  a pipe (O_CLOEXEC) is its stdout; stderr -> /dev/null (or a memfd "awl-advisor-err" for AWL_ADVISOR_CMD).
  Errors: `not run: no memfd or pipe for the subagent`, `not run: fork failed`, `not run: AWL_ADVISOR_CMD is too long`.
- Child: `setsid()`, dup2s, `prctl(PR_SET_PDEATHSIG, SIGINT)`, unblock signals, then either
  `/bin/sh -c <AWL_ADVISOR_CMD>` with `sys.childEnvp(sys.envp)` (awl's own settings removed), or
  `/proc/self/exe --sub -r <file> [--trust]` with env from `agents.childEnv(&ce, agent.cfg.model, "plan", true)`
  (advisor: `childEnvAt(&ce, advisor.model orelse me, "plan", true, advisor.server)`); `agent.budget_tokens =
  s.share` is set in the child before building the env. On exec failure the child prints to its stdout
  `AWL_ADVISOR_CMD could not start: /bin/sh is missing` / `the subagent could not start (its environment or the
  model name is too large)` and `exit_group(127)`.
- Parent: `s.share = agent.subShare(k)`; `agent.granted += s.share`.
- `endSub`: `agent.granted -= share`; `u = session.usageSince(file, from)`; `agent.countSub(u.in, u.out, u.cached,
  u.requests)`; when requests > 0 appends
  `\n[subagent: {d} requests, {d} tokens in, {d} out; session (pass it as session for a follow-up): {file}]`.
- `interrupt(pid)`: SIGINT then up to 40 x (wait4 WNOHANG, sleep 25 ms). `halt`: interrupt, else SIGKILL to
  `-pid` and `pid` and wait; always `kill(-pid, SIGKILL)`; close fd.
- `agentInvalid`: `not run: the prompt is empty; put the task and everything it needs in it`;
  `not run: {s} is not a subagent of this session; pass the session an agent result here named, or leave session out`.
- `advisorPrompt`: `advisor_preamble` (line 1067 verbatim) + `\n\n<question>\n{q}\n</question>` + per file (max
  8) `\n\n<file path="{xml-escaped & < "}">\n{read output}\n</file>` + `\n\n({d} more files were named; only the
  first 8 are attached)`; redacted.
- `runAgy`: spawn kind `.agy` capturing stdout into `agy_out`, stderr to a memfd; `agy.parse`, `agy.report(parsed,
  model, stdout, stderr, last_exit, out)`; exit 3 -> `\n[quota] ` + `quota.brief`; overflow -> cut to
  `out_cap - 400`, `redact.edge`, `\n[… agy's answer was cut here; ask it for the rest in a follow-up (its
  conversation) …]`.
- /agy texts: lines 931-1010 verbatim (unit test pins `agyModelLine` outputs).

- Background agents: `keepBg` puts the Sub in a free `bg` slot with `id = ++job_seq` (ids shared with jobs) and
  the first 60 prompt bytes ("\n" -> " "): `started background agent {d}; its answer comes as a message when it
  is done: do not wait or poll for it. Stop it with agent stop={d}.`; no slot: `not run: too many background
  agents ({8}); stop one with agent stop first` (refuse awl). `stopBg`: `stopped background agent {d}` (+endSub
  text) / `no background agent {d} is running (a finished one's answer has already come)`.
  `pub fn stopBgAll() void`. `finishBg` (from reapJobs when the pipe is readable): prints
  `[background agent {id} ({what}) is done; its answer:]\n` then the answer (spawn kind .agent on the saved Sub),
  patching the phrase IN PLACE to `has failed; it said:` when it failed (both phrases have equal length - a
  comptime assert), `addEnd(...)`, `endSub`, "\n".

### 6.C  Guards, approvals for network/MCP, fetch, sandbox readiness, bad arguments, aliases (lines 1375-2020)

#### Globals
`pub var notes = Buf(16<<10)` (what `tell` said to the model this call, one per line; agent.zig shows them to
the user), `pub var asking_once = false` (y/n only question), `var guard_ok`, `var net_once`, `var ro_once`,
`told_not_started`, `told_lock: u64` (hash of the last reason shown), `workdir()` static buffer.

#### Public
```zig
pub fn tell(out: *Buf, comptime f: []const u8, a: anytype) void    // print to out AND to notes (+ "\n")
pub fn sweepGuarded(out: ?*Buf, git: bool) bool                    // after every call: guarded paths a command created are moved aside
pub const arg_aliases: [20][2][]const u8                           // {alias, awl name}; list at lines 1958-1964
pub fn aliased(args: []const u8, a: Allocator) []const u8          // rename alias KEYS in every object of the JSON text
```
#### Private, by job
- `outside(path, out)`: `not written: {path} {sandbox.whyHidden}` / `not written: {abs} is outside the sandbox
  (writable: the project {root}, /tmp, build caches; the user can add AWL_SANDBOX_WRITE=dir)` (refuse sandbox).
- `guarded(name, path, out)`: guarded path (sandbox.guardedPath) asks every time in every mode (`asking_once`);
  nobody to ask: `not written: {abs} is guarded (git config and hooks run outside the sandbox; AGENTS.md and
  skills instruct later sessions). Only the user can approve this, in a terminal session.`; ask_why = `A guarded
  file: it runs outside the sandbox or instructs later sessions.`; ask_reason = `change a guarded file (git
  config, hooks, AGENTS.md or skills)`; record kind "guarded"; yes/always -> `sandbox.allowGuarded(abs)`,
  `guard_ok = true`; no -> `The user declined this {name} call to {abs}.`.
- `networkApproved`: full mode -> by mode; nobody: `not run: the network is off in the sandbox and only the user
  can approve a command that needs it, in a terminal session. Do without it, or ask the user to run the command
  with !`; ask_why `It gets the network, for this call only.`, ask_reason `use the network`, record "network";
  no -> `The user declined network access for this command. Do without it, or ask the user.`.
- `mcpApproved`: same shape; `not run: an MCP tool runs outside the sandbox, and only the user can approve each
  call, in a terminal session (or with AWL_MODE=full). Do without it.`; ask_why `An MCP server's tool: it runs
  outside the sandbox (this call only).`; ask_reason `run an MCP tool`; record "mcp"; question text
  `{name} {args}`; no -> `The user declined this MCP call. Ask what they want, or do without it.`.
- `sweepGuarded` wording (ui.note for the user + `tell` for the model): lines 1421-1443 verbatim. `blockedGuarded`
  (a line with "Device or resource busy" or "Read-only file system" naming a guarded path other than /.git and
  /HEAD, or `sandbox.namesLock(line)`), `simpleGit`, `guardedHint` (two variants, lines 1474-1482 verbatim).
- `hideStopped(out)`: translates `sandbox.watchStopped(&note)` codes (0 none, 3 hidden path changed, 4 replaced,
  5 terminal socket, 6, other) to texts at lines 1784-1794; `terminalNote`, `replacedNote`.
- `sandboxReady(out)`: texts at lines 1825-1850 (bwrap/docker missing, `notLocked`, hideProblem, not ready,
  restarted). `notLocked`: `not {what}: {first line of why} awl cannot keep its own settings from commands here.
  Only the user can solve this: tell them awl shows how on their screen, and do not work around it.`
- fetch: `fetch(url0, out, any_site)`: sets `http.idle_ms = 30_000` for the call; manual URL split (fragment
  dropped; `http.parseUrl(scheme://host[:port])`, `u.base = path+query or "/"`); `http.resolve`, `http.connect`,
  `http.send(fd, u, "GET", "", null, &.{}, false)`, `resp.readHead()`, `resp.status`, `resp.location_b/_n`,
  `resp.html`, `resp.body()` chunks (max 8 MiB kept). Redirects: up to 5; Location absolute (http:// https://
  case-insensitive), `//host/path` (keeps scheme), `/path`, or relative to the last `/`; cross-origin
  (`origin()` = scheme://host[:port], compared case-insensitively) only when `any_site`, else
  `not fetched: {url} redirects (HTTP {d}) to another site: {dest}. The user allowed only the URL asked about;
  fetch the new URL to ask for it.`. Errors `not fetched: {url}: {why}` with why in: `not an http:// or
  https:// URL`, `cannot resolve the host name`, `cannot connect`, tls.detail, `the request failed`, `no HTTP
  reply`, `more than 5 redirects`, `redirect URL too long`, `the reply broke off`, `cannot save it under /tmp`.
  Body (HTML through `htmlText`) saved to `/tmp/awl-<pid>-<seq>.txt` (`log_flags`: O_CREAT|O_EXCL|O_NOFOLLOW...,
  0600, 8 tries), then `[HTTP {d} from {url}; {d} bytes{ as text}, saved in {path}]\n` and the file shown by
  `read(path, 1, null, out, true)`. Returns `status < 400`.
- `htmlText`: tag stripper (block tags list at line 1704 end the line; td/th add a space; script/style skipped
  to their closing tag case-insensitively; comments skipped; whitespace collapsed outside `<pre>`; entities amp
  lt gt quot apos nbsp(-> space) and `&#N;`/`&#xN;`, invalid code point -> U+FFFD; entity must have `;` within 12
  bytes). Unit test pins the output.
- `badArgs(out, name, args, r)`: status invalid; not valid JSON (`std.json.validate`) -> `invalid arguments for
  {name}: not valid JSON (was the call cut off?)`; else `invalid arguments for {name}: missing {a, b}` (required
  keys whose `"key"` text does not occur in args; edit also `old_string + new_string (or edits)`) or `invalid
  arguments for {name}: a field has the wrong type`; then from the SCHEMA TEXT (searching `"name":"{name}"`
  then `"properties":`, top-level keys via `Keys`, `"required":[...]`): `. {name} takes k1 (required), k2, ...`
  and `; this call also had x, y` for unknown top-level keys of the call. The schema strings are therefore
  parsed at run time - keep them as data.
- `Keys` iterator: top-level keys of a JSON object text (depth tracking over `{[ ]}`, strings with escapes).
- `aliased`: one pass collecting every object key (object ids; arrays are not objects; depth > 64 -> unchanged;
  unterminated string -> unchanged); a key is renamed when it is an alias, its object has no key with awl's name
  and no earlier key of that object was renamed to the same name; output is the text with key names replaced
  (values untouched). Tests in part D.

### 6.D  Files: errors, path hints, read, PDF, write, todo, edit (lines 2020-3000)

#### Constants / globals
`read_budget = 16*1024` (bytes shown without a limit), `not_seen`, `poppler_hint`, `pdf_pages = 3`,
`in_docker_pdf_text`, `log_flags` (O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC), `log_cap = 64<<20`,
`log_capped = "\n[awl: log capped at 64 MB; the command went on]\n"`,
`pub const todo_marker = "Checklist (current):"` (context elision keeps messages that carry it),
`max_edits = 64`, `Pair{old,new}`, `Span{at,len}`, `Map{bytes}` (an mmap of a file, `deinit` munmaps).

#### Public
```zig
pub fn pathHint(out: *Buf, path: []const u8) bool   // " Did you mean X?" / " Close names in DIR/: a, b"
pub const todo_marker
```
#### Private, by job
- `errMsg(out, what, path, e)`: `{what} {path}: {reason}` where reason = NotFound `no such file or directory`
  (+ pathHint), Access `permission denied`, IsDir `is a directory`, NotRegular `is not a regular file (a pipe,
  socket or device)`, Hidden -> sandbox.whyHidden (refuse sandbox), Exists `already exists`, else
  `@tagName(sys.last_errno)` (the errno enum's NAME, e.g. `NOSPC`, `ROFS` - needs an errno-name table in Blood).
- `pathHint`: path <= 1024 and missing. Deepest existing ancestor `dir`; `miss` = rest. (1) drop leading folders
  of miss: first `dir/<suffix>` that exists and is not hidden -> ` Did you mean {c}?`; (2) if miss has a `/`:
  `findUnder` DFS (depth 3, at most 400 directories opened, skips dot folders and node_modules, getdents64 with
  d_type == DT_DIR) for `sub/miss`; (3) names in `dir` sharing a case-insensitive prefix of >= 3 bytes with the
  first missing component: keep the 5 best (replace weakest when strictly better), print in SLOT order
  ` Close names in {dir}/: a, b`. Nothing for a hidden dir.
- `missingHints(out, base)`: scans a command's output for `: No such file or directory` lines; the word before
  (after the last of space ' " `), absolute, at most 2 distinct -> `\n[{p} {whyHidden}]` or
  `\n[{p} does not exist.{hint}]` (dropped when there is no hint).
- `mapFile(path)`: open O_CLOEXEC|O_NONBLOCK (a FIFO must not block), statx by fd (AT_EMPTY_PATH): IsDir /
  NotRegular; `sandbox.fdPath(fd)` (readlink /proc/self/fd/N) checked with `sandbox.hidden` (Hidden; also when
  the path cannot be read and `sandbox.enforce`); size 0 -> empty; else mmap PROT_READ MAP_PRIVATE.
  Blood: read the whole file into a Vec instead (files are capped anyway by out caps; edit's 1 GiB `conv`
  reservation shows large files are expected to work, so do not cap below ~1 GiB).
- `read(path, offset, limit, out, see)`: hidden -> `not read: {path} {why}` (refuse sandbox); `reads.sign(path)`
  before and `reads.saw(path, abs, sig, bytes)` after mapping (only when `see`); `(empty file)`; image
  (`image.mimeOf`) -> `readImage`; `%PDF-` -> `readPdf`; NUL in the first 8192 bytes -> `(binary file, {d}
  bytes)`; else `showLines`.
- `showLines(b, offset, limit, out)`: BYTE-FOR-BYTE format. Lines split on "\n" (a trailing empty piece is not a
  line), "\r" trimmed from line ends; start = max(offset,1); at most min(limit or 2000, 2000) lines; byte cap =
  read_budget when no limit else out_cap, checked as `shown_bytes + min(len,2000) + 24 (+ mark) > cap` -> stop
  at the first line that does not fit; a line number prefix `{n}→` (U+2192) only on the FIRST shown line, on
  every line with n % 10 == 0, and on the line after a redacted key; lines over 2000 bytes are cut (minus
  `redact.edge`) + `…`. Redaction is interleaved: `redact.Keys{.s=b}` with `.cut(lo, hi)`, `.start`, `.end`,
  `Keys.mark`; a multi-line key shows the mark once and skips its remaining lines. Past the end ->
  `offset {d} is past the end ({d} lines)` (false). Truncated: without limit
  `[lines {a}-{b} of {n} ({bytes} bytes); grep for what you need, or read on with offset={b+1} limit=2000]`,
  with limit `[lines {a}-{b} of {n}; use offset={b+1} to continue]` (both via `tell`, no trailing newline).
  Uses pointer subtraction (`@intFromPtr(line.ptr) - @intFromPtr(b.ptr)`) for the line's offset: track the
  offset explicitly in Blood.
- `readImage`: `{path}: {mime}, {d} bytes; ` + `not attached here (only the model's own read attaches an image)`
  | `not shown: {image.no_vision}` | `not shown: over the 10 MB an image may be` | `not shown: too much image
  data in one step; read it in the next step` | `not shown: at most 8 images per step; read it again in the next
  step` | `the image is attached below` (+ `image.unsure` unless `image.listed`).
- `readPdf`: needs `sys.systemTool("pdftotext")` (`{path} is a PDF; it needs poppler's pdftotext, which is not
  installed (Arch: pacman -S poppler; Debian/Ubuntu: apt install poppler-utils; Fedora: dnf install
  poppler-utils)`); `sandboxReady`; PDF bytes into memfd "awl-pdf" as the tool's stdin; argv
  `pdftotext -layout -q - -` through `image.capture(argv, fd, sandbox.on, true, into, cap, 30_000)`; failure
  `{path}: pdftotext could not read this PDF (damaged, encrypted, over 64 MB of text, or over 30 s{docker
  note})`; `pdfPages` turns form feeds into `--- page N ---\n` + page text (trailing newlines trimmed) + "\n";
  `scanned` = fewer than 8 non-space bytes per page -> render with `pdftoppm -png -r 100 -f N -l N -` three
  pages per call from `offset`, each attached as `{path} page {N}`; texts at lines 2347-2403.
- `mkdirs(real)`: from an O_PATH fd of "/", per component `mkdirat(fd, name, 0755)` then
  `openat(fd, name, O_PATH|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)`; never through a symlink.
- `write(path, parts, out)` (also undo's restore callback): resolve; leaf 1..255 bytes; `sandbox.userHidden` ->
  Hidden; `sandbox.unlockable()` -> notLocked("written"); `sandbox.writable` else Access; mkdirs; open the
  directory O_PATH; its real path via fdPath; re-check hidden/writable on `dreal/leaf`; guarded and not
  `guard_ok` -> `not written: {freal} is guarded and this call was not approved for it` (refuse sandbox); temp
  name `{leaf}.awl-{x}` (x = 4 random bytes from getrandom as lowercase hex of the little-endian u32, no
  padding); mode = existing file's `mode & 07777` (statx relative to dfd) else 0644;
  `openat(dfd, tmp, O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC, mode)`; write all parts; `renameat`; on
  failure `unlinkat` the temp and errMsg Sys; `reads.wrote(freal, parts)`.
- `todo(items, out)`: > 50 -> `too many items (max 50); group them`; statuses pending doing done skip else
  `unknown status "{s}" for "{text}"; use pending, doing, done or skip`; output `Checklist (current):` then per
  item `\n[x]|[>]|[-]|[ ] {text}` then `\n({done}/{n} done)`.
- edit: `editFile(path, pairs, out)`: empty old -> (label) `old_string is empty; use write to create a file`;
  map file; `crlfPair` per pair (when the old text is found on a CRLF line, the new text is converted to CRLF;
  when not found and the file has CRLF, both are converted); the quote-escape rescue (old text not found,
  contains `\"` or `\'`, and the text with those backslashes dropped occurs exactly once -> use unescaped old
  AND new); `editIn` (below). `replaceAll`: `old_string is empty`; not found -> `old_string not found in
  {path}.` + missHint or ` Read the file and copy the text exactly, including whitespace.`; builds the new body,
  remembers the first 3 replacement spans; `dry` (preview) only shows the diff; else write, `ui.diff`,
  `replaced {d} occurrences in {path}` [+ ` (the first {d} shown)`] + `showChanged`.
- `showChanged(text, spans, out)`: `; the file is now empty` or `:\n` + for each span the changed lines with one
  line of context each side, numbered like read (first line of each part and every 10th), parts separated by
  `…\n`, redaction-aware, capped at about 3 KiB. (Rest in part E.)

### 6.E  Edit results, PathSet, background jobs (lines 2697-3350)

#### Globals
`var dry` (preview: compute and show the diff, write nothing), `Kind = enum { bash, find, agent, agy }`,
`pub const PathSet` (64 paths of up to 200 bytes; `note(p)` dedups, `list(out)` one per line with "\n" -> " "),
`pub var files_read`, `pub var files_changed`, `Job` (pid, grp, id, log[96], cmd[60], inner, stopped, end, code,
t0, line[300]), `jobs[32]` (16 jobs + 16 "held output"), `job_max = 16`, `job_seq` (shared id counter with
background agents), `spawn_t0`, `past[8]` (last ended jobs, newest first), `pub const End = struct { id, agent:
bool, how: enum { exited, stopped, ended, done, failed }, code: u32, ms: u64, line[300], line_n }`,
`ends[40]` ring, `pub const JobView = struct { id, cmd, log, t0, end, code, stopped, held }`,
`pub const Stop = enum { stopped, ended, left }`.

#### Public
```zig
pub fn isGuarded(path: []const u8) bool
pub fn reapJobs(out: *Buf, held: bool) void       // notices for finished jobs/agents; wait4(WNOHANG)
pub fn agentsRunning() usize; pub fn jobsRunning() usize; pub fn shellJobs() usize
pub fn waitJobs(ms: u64, out: *Buf) error{Cancel}!void   // poll(pidfds + bg pipes + sys.sigfd)
pub fn addEnd(e: End, what: []const u8) void; pub fn endAt(text: []const u8) ?*End   // by "[background job|agent N (" prefix
pub fn jobViews(out: []JobView) []JobView          // oldest first (insertion by id)
pub fn stopJob(id: usize) Stop                     // TERM to -group, KILL after 25 x 20 ms
```
#### Edit result wording (BYTE-FOR-BYTE; tests/e2e.sh and tests/tui.py grep these)
- `editLabel`: `edit {k} of {n}: ` prefix only when n > 1.
- `old_string not found in {path}.` + missHint | ` Read the file and copy the text exactly, including
  whitespace.` [+ ` No changes were made.` when n > 1].
- `old_string matches {d} places in {path}. Add surrounding lines to make it unique.` [+ ` No changes were made.`]
- `edits {a} and {b} overlap in {path}; merge them into one edit. No changes were made.` (1-based, a < b).
- success, one pair: `edited {path} at line {L} (-{m} +{p} lines)`; several: `edited {path}: {n} changes at lines
  L1, L2 (-{m} +{p} lines)` (lines in file order; m/p = newline count + 1 per pair summed); then (defer order
  matters: LIFO) ` (matched after removing backslashes before quotes; new_string unescaped the same way)` and
  then `showChanged`.
- `missHint`: trims old; `matchedPrefix` = longest prefix of old occurring in the file by BINARY SEARCH on the
  prefix length (monotone); under 8 bytes retry without a leading `` ` `` `'` `"`; still < 8 -> false. Whole
  text matches (after trimming): ` It occurs at line {d} with different whitespace around it: \`{s}\`` /
  ` Without its leading {c} it occurs at line {d}: \`{s}\``. Else ` It` / ` Without its leading {c} it` +
  ` matches the file up to line {d}, where the file has ` + quoted(file line part) + ` and old_string has ` +
  quoted(old line part) + [` (whitespace differs)`] + `.`; `quoted` = `an empty line` or `` `{s}` ``;
  `around(line, col)` = at most 160 bytes starting up to 60 before the column, UTF-8 safe; redaction mark
  replaces a part holding a key.
- `showChanged` line format: `{n}→` on the first line of each part and every 10th; lines over 400 bytes show
  400 bytes from about 100 before the first change (when it is beyond byte 300), with `…` before/after and
  ` [this line has more changes further on; read it to see them]`; overflow
  `[… more changed lines; read the file to see them]\n`.
- `editIn` builds the result from segments in one Buf sized exactly (`Buf` truncation is the bound), sorts the
  matches by insertion sort, computes spans with a running signed shift.

#### Background jobs
- `startJob(cmd, out)`: slot or `too many background jobs (16); stop one with kill first` (refuse awl); log
  `/tmp/awl-{pid}-job{seq}.log` created with `log_flags` 0600 (8 tries on EEXIST, each bumping seq);
  `sandbox.begin()`; pipe for the in-sandbox pid when sandbox.on; fork; child: setsid, stdin /dev/null,
  stdout+stderr -> log, unblock signals, `sandbox.envp(sys.envp, &env)`, `sandbox.execIn(&av, e, cwd, pp[1],
  true)` or execve `/bin/bash -c cmd`; parent reads the decimal pid the sandbox reports (shown to the model).
  Text: `started background job {id} (pid {shown}); output goes to {log}. You are told when it exits: do not
  sleep or poll for it. awl stops it on exit{life}. Stop it with: kill -- -{shown}` with life =
  `, like anything started in the sandbox; if it must keep running, report how to start it` |
  `; detach what must keep running instead (setsid, all I/O redirected)`. `summary.ran = .{ .background = id }`.
- `adoptJob` (a foreground command still running at its timeout becomes a job): double-fork a drainer that
  copies pipe -> log; `holdOutput` (the command exited but a `cmd &` child holds the pipe): drainer in its own
  process group, job with `grp` = the command's group. `drain`: moves pipe/log to fds 0/1 (via F_DUPFD >= 10),
  stderr -> /dev/null, `close_range(3, max)` (fallback close 3..1023), copies until EOF, stops writing at 64 MiB
  after appending `log_capped`.
- `reapJobs` notices (one per line, the model sees them at the top of the next tool result or as a message):
  `[background job {id} ({cmd60}) exited with code {d}; output in {log}]\n`,
  `[background job {id} ({cmd60}) was stopped by the user; output in {log}]\n`,
  `[background job {id} ({cmd60}) ended: nothing holds its output any more; output in {log}]\n`; code =
  exit status or 128 + signal; code > 128 -> `hideStopped(out)`; then background agents whose pipe is readable.
- `seeEnds`: `waitid(P_PID, pid, &si, WEXITED|WNOHANG|WNOWAIT)` to learn an end without reaping (siginfo field
  layout!). `findProc(parent|group, id)`: scans /proc/*/stat (`PID (COMM) STATE PPID PGRP`, split after the
  LAST `)`). `ownGroup(grp)` = kill(grp, 0) == ESRCH. `opMoved` texts (line 3210).
- `waitJobs`: `pidfd_open` per awaited job + bg agents' pipe fds + `sys.sigfd`; poll loop until `out` is
  non-empty or the time is over; signal -> `sys.drainSignals()`, Cancel; 10 ms nap when a pidfd fired before
  wait4 can reap.

### 6.F  killJobs, live preview, spawn, output shaping (lines 3346-3925)

#### Globals
`pub const Preview` (the running command's newest output for the TUI's live area: `raw[32K + stub_max]`, `n`,
`cr`, `cut`, `on`, `lines`, `shown`, `last`, `fresh`, `made`, scratch `a`, rendered `b[8*room]`, `b_n`; consts
`cap = 32<<10`, `every = 1 s`, `lost = 1024`), `pub var running: Preview`, `tail_ring[out_cap/2]`,
`tail_line[12K]`, `log_seq`.

#### Public
```zig
pub fn killJobs() void              // on exit: stopBgAll; TERM groups; wait up to 10 x 50 ms; KILL; then sandbox.stop(), sweepGuarded(null,false), sandbox.sweepOps(opMoved)
pub fn liveText(s: []u8, lost: usize, open: bool) []u8   // in place: collapse \r frames, redact.scanPart, fit.plain, scan again
pub const Preview / pub var running; Preview.text(now) []const u8   // re-made at most once a second
```
#### spawn(argv, timeout_ms, out, kind, model, sub) error{Cancel}!bool   (the process runner; hardest OS piece)
- `adoptable = model and kind == .bash and !net_once and !ro_once`. `sandbox.acting()` for agy, else
  `sandbox.begin()` for model commands (not ro_once); `sandbox.foreground(model)` for the duration.
- Child (unless `sub` given: then only its pipe is read): pipe2(O_CLOEXEC); fork; `setsid`; stdin /dev/null;
  stdout = pipe; stderr = pipe (agy: its stderr memfd); `sys.unblockAll()`; env: model ->
  `sandbox.envp(sys.envp, &env)` and `sandbox.execOnce(argv, e, cwd, net, ro)` (one-off sandbox with network or
  read-only project) or `sandbox.execIn(argv, e, cwd, pp[1], false)` (session sandbox; reports the inner pid on
  `pp`) or plain `execve`; user command -> `execve(argv, sys.childEnvp(sys.envp, &env))`; `exit_group(127)`.
- Parent loop: `poll` 5 fds: pipe, `sys.sigfd` (Ctrl-C -> cancelled), pidfd of the child (exit known even while
  a grandchild holds the pipe), `sys.key_fd` when the TUI ticks (`sys.keyTick()`), `sys.eventPoll()`
  (`sys.runEvent()`); wait = time to deadline, capped by `sys.tick_ms`, 100 ms after exit; `sys.maybeTick()` on
  idle; a bash command still writing 1 s after its exit, or quiet 100 ms after exit without EOF, is `held`.
  Each chunk (16 KiB): `agents.beat()`, tee to the log file `/tmp/awl-{pid}-{seq}.log` (bash only; up to 64 MiB
  + `log_capped`), `running.feed`, then head/tail capture:
  - bash: head 8 KiB appended to `out` byte by byte with progress-frame collapsing (`text\r` restarts the line
    unless followed by `\n`); afterwards bytes go through a 12 KiB line buffer (`tail_line`, so a `\r` can drop
    its frame) into the ring `tail_ring` with cap 12 KiB.
  - others: head = out_cap/2 (agy: all the room in `out`), tail ring out_cap/2.
- After the loop: timeout + adoptable -> `adoptJob` (job continues, text below); else kill: agent/agy first
  `interrupt` (SIGINT, 1 s), then `kill(-pid, KILL)` AND `kill(pid, KILL)` (the group may not exist yet), wait4
  (EINTR loop), `kill(-pid, KILL)` again; `held` -> `holdOutput`.
- Output: bash with a log -> `shape(...)`; else tail appended with
  `\n[… {d} bytes of the answer omitted; a follow-up (its session) can ask for that part …]\n` (agent) or
  `\n[… {d} bytes omitted …]\n` (keys cut by the omission are removed on both sides: `redact.edge`,
  `redact.lead`). `said_to = out.len` for bash.
- Endings (exact): adopted -> `\n[still running after {s} s: it continues as background job {id} (pid {p}); its
  output goes on in {log}. Read or tail that file when you need the rest; stop it with: kill {"" | "-- -"}{p}]`,
  status timeout, returns TRUE; the log is unlinked when nothing was dropped and not kept; cancelled ->
  `\n[interrupted by user]` + error.Cancel; timeout -> `\n[timed out after {s} s; process group killed]`
  (last_exit = agy.timed_out); find with no output `no files found`; agent with no output `the subagent ended
  without an answer`; exit 127 with no output `command not found`; nonzero `\n[exit {d}]`; code > 128 or 126 ->
  hideStopped; nonzero and nothing dropped (not agent) -> missingHints; kept -> `\n[a process it started in the
  background still has this output open: what it writes goes on in {log} (background job {id}). awl stops the
  original process group on exit. If the task requires a persistent service, use a service manager or a separate
  session with all streams redirected, then verify it from another command]`; bash exit 0 without output
  `(no output)`. `summary.ran` = exited{code} | timed_out | interrupted | background{id}.
- `shape(out, base, tn, tail_cap, dropped, total, nl, log_path)`: nothing dropped -> head+tail, `collapseCr`.
  Else head cut back to its last whole line (or UTF-8 boundary minus a split key), tail advanced to its first
  whole line (or UTF-8 boundary / `redact.lead`), the rest of a private key whose BEGIN was cut is removed, and
  the marker: `\n[… lines {a}-{b} of {n} omitted` | `\n[… part of line {a} of {n} omitted` +
  `: the full output ({kb} KB) is in {log}` | `: the output ({kb} KB) is in {log} up to its first 64 MB` +
  `. Read them with sed -n '{a},{b}p' {log}, or search it with grep -n PATTERN {log}; they were not searched, so
  look there before you conclude something is missing …]\n` (kb = (total+1023)/1024; a = head lines + 1;
  b = max(a, lines - shown)).
- `collapse(s, after)` in place: each line keeps what follows its last `\r` not followed by `\n`; `\r\n` -> `\n`;
  also returns where the first fresh line/frame after byte `after` starts. `utf8Floor`. `keptTail` rotates the
  ring (std.mem.rotate).
- `Preview.feed/trim/make`: keeps the newest 16-32 KiB with frames collapsed as they come; `trim` keeps a
  private key's BEGIN line via `redact.stub`; `make` copies and runs `liveText(.., lost or 0, true)` then
  `ui.plainText(&b, ..)`.

### 6.G  Tests of tools.zig (65 `test` blocks)
Unit tests run real processes (`/bin/bash`), real files under `/tmp/awl-test-<pid>/` and the real job table; they
are the executable specification of this module and almost every expected string is exact. Groups:
- prefixes (2): `sessionPrefix` accepted / refused command tables; agy model line (1).
- htmlText (1): exact output `T\nFormat\nA <b> & c's page.\n  x = 1\n  y\none\nt€o &bogus; &\nk v\n`.
- stopJob (1): group kill, TERM-ignoring child, `reapJobs(held=false)` silent, exact stopped notice.
- Preview / liveText (10): no credential byte ever shows, for 7 key shapes (GitHub token, Anthropic key, JWT, AWS
  id, RSA PEM, aws_secret_access_key line, id+secret pair), in colour, with prefixes (`cat -n`, `grep`, diff,
  indent, JSON `\n`), split at EVERY byte offset between two reads and at every trim point; digits-only output
  keeps showing; long progress bar -> last frame; `"red 2Jok\n99% of "` (control/OSC/CSI removed, the word being
  written withheld); AWL_REDACT=off shows everything. These are exhaustive loops, the strongest check of
  redact.scanPart/stub/edge/lead/keyLike/pemRest: port redact first and port these tests with it.
- path hints (1), CRLF edit/read (1), write/read/edit basics (1), read budget 16 KiB (`16348 + 98` bytes exact;
  `[lines 1-693 of 2000 (46000 bytes); ...offset=694 limit=2000]`) (1), no-gap rule (1), key cut at 2000 bytes
  (1), private key lines in read for every offset 1..44 x limit {null,1,2,9,30} with line numbers staying
  right (`1→one\ntwo\n[REDACTED]\n43→last\nend\n`) (1), multi-edit all-or-nothing (1), multi-edit CRLF (1), edits
  list through `run` (1), JSON-escaped quotes rescue (1), bad arguments (6 exact strings) (1), aliases (1),
  grep/find pointed at bash (1), schema names per build/subagent (1), 10th-line numbering (1), replace_all
  (` (the first 3 shown):\n1→Q\n\n3→\nQ\n\n6→\nQ\n\n`) (1), showChanged (1), todo (1).
- jobs (3): start/log/exit notice/killJobs under 1 s; waitJobs notice or nothing at its limit; agent stop id.
- missHint (8): whitespace-only, first differing line, near miss, stray backtick x2, long line window (159 y +
  Z), UTF-8 cut, no hint.
- spawn (11): pipe held by `sleep 5 &` returns in < 2 s with the held notice; server output goes on in the log;
  cut on whole lines with numbers (5000 lines), progress frames in head and tail; `collapseCr`/`utf8Floor`;
  killJobs SIGKILLs a TERM-ignoring holder; 16 held slots + separate job slots; a drainer does not keep awl's
  stdout open after awl dies; exit code `hi\n\n[exit 3]`, 200000-byte line -> `[… part of line 1 of 1 omitted:
  the full output (196 KB) is in /tmp/awl-`, `small\n`, timeout kills a grandchild; keys cut at head/tail; colour
  codes cut by the omission (every offset); rest of a private key removed.
- numbers (1): `"limit":"2"`, `"timeout":1.0` accepted, `1.5` refused; timeout -> adopted background job.
- pdfPages (1), scanned (1), image read vs advisor file (1), AWL_SANDBOX_HIDE through read/write/edit incl.
  symlinks and hard links with `sandbox.enforce` both ways (1), fetch redirect origins (1).

### 6.H  Imports of tools.zig and direction
| module | symbols used | direction |
|---|---|---|
| sys | open, close, read, readFile, writeAll, exists, check, z, nowNs, last_errno, envp, childEnvp, unblockAll, sigfd, drainSignals, tick, tick_ms, key_fd, keyTick, maybeTick, eventPoll, runEvent, systemTool, fd_t | leaf (essential) |
| buf | Buf, str | leaf |
| ui | tool, note, noteAs, diff, shorten, plainText, quiet, oneshot | tools -> ui essential |
| sandbox | on, net, no_net, missing, backend, root, enforce, ended, guarded, changed, begin, stop, acting, foreground, envp, execIn, execOnce, ready, unlockable, hideProblem, hidden, userHidden, whyHidden, writable, guardedPath, allowGuarded, resolve, absolute, fdPath, sweepGuarded, sweepOps, watchStopped, watchUnsaid, blindBy, lostAt, namesLock, findHidden/hideLinks (tests) | tools -> sandbox essential; sandbox must not import tools |
| undo | snapshot, shellBefore, shellAfter, noteSnap, appendChanges, changes_on, undo, undoFrom, gitName, copyLast | tools -> undo essential; undo calls back through function pointers (`&write`, `&hadRead`): keep that shape |
| reads | begin, check, words, note, sign, saw, wrote | tools -> reads |
| redact | on, scan, scanPart, edge, lead, find, stub, stub_max, keyLike, pemRest, Keys{cut,start,end,mark}, marker | tools -> redact |
| fit | plain | leaf |
| jint | Int(T), Str | leaf (JSON argument leniency) |
| image | mimeOf, attach, vision, no_vision, listed, unsure, capture, max_bytes, max_images, seenCount, dropSeen | tools -> image |
| http, tls | parseUrl, resolve, connect, send, Response{readHead,body,status,location_b,html,deinit}, idle_ms; tls.detail | tools -> http |
| mcp | tool(name), call(i, args, out), why-not-started text | tools -> mcp |
| agy, quota | argv, parse, report, timed_out, found/model state; panel, brief | tools -> agy/quota |
| summary | ran (tagged union: not_run, exited{code}, timed_out, interrupted, background{id}) | tools -> summary |
| session | path, isChild, newChild, usageSince, record(kind, fmt, args), locked | tools -> session essential |
| agents | Server, childEnv, childEnvAt, cutUtf8, beat | CYCLE (agents.bgAsk reads tools.ask_*, sets tools.ask). Essential direction: tools -> agents; give agents the ask state through a small `approval` module |
| agent (lazy `@import` inside functions) | timeLeftMs, subShare, granted, budget_tokens, countSub, cfg.model | CYCLE agent <-> tools. Essential: agent -> tools. Break by moving the budget/deadline state into a leaf `budget` module |
| plan (lazy) | on, schema_then | leaf-ish |
| skills (lazy) | project_trusted (for `--trust`) | leaf flag |
| build_options | no_todo | build flag |

### 6.I  OS facilities, paths, env, programs (tools.zig)
- Syscalls: fork, execve, exit_group, setsid, setpgid, dup2, fcntl(F_DUPFD), close_range, pipe2, poll,
  pidfd_open, wait4 (WNOHANG), waitid (WNOWAIT), kill (pid, -pgid, signal 0), prctl(PR_SET_PDEATHSIG),
  memfd_create, lseek, open/openat (O_PATH, O_NOFOLLOW, O_EXCL, O_NONBLOCK, O_DIRECTORY), mkdirat, renameat,
  unlinkat, statx (AT_EMPTY_PATH), mmap/munmap, getdents64, getcwd, getpid, getrandom, nanosleep, readlink via
  sandbox.fdPath.
- Paths: `/tmp/awl-<pid>-<n>.log` (command logs), `/tmp/awl-<pid>-job<n>.log`, `/tmp/awl-<pid>-<n>.txt`
  (fetch), `<leaf>.awl-<hex>` temp files, `/proc/self/exe`, `/proc/<pid>/stat`, `/proc`, `/dev/null`,
  `/usr/bin/fd`, `/bin/bash`, `/bin/sh`, `/usr/bin/bwrap` (message only).
- Programs: bash, sh, fd, pdftotext, pdftoppm, agy, docker/bwrap (through sandbox), awl itself (`--sub -r FILE
  [--trust]`).
- Env named in messages or whose state lives here: AWL_MODE, AWL_NETWORK, AWL_SANDBOX, AWL_SANDBOX_WRITE,
  AWL_SANDBOX_HIDE, AWL_DEADLINE, AWL_ADVISOR, AWL_ADVISOR_URL, AWL_ADVISOR_CMD, AWL_ADVISOR_MAX, AWL_REDACT,
  AWL_CHANGES (values are parsed in main/agent/sandbox; tools holds the state they set).
- Wire formats: the tool schema JSON (copy the literals), tool results (plain text), session records
  (approval, mode, network).

### 6.J  Zig techniques needing thought in Blood
- `anytype` duck typing (`agentRun(calls)`, `startAgents(rest)`, `todo(items)`, `tell(out, comptime fmt, args)`)
  -> traits/generics or concrete types. `tell` is a variadic format; if Blood has no user-level variadic
  formatting, format first then call `tell(out, text)`. UNVERIFIED.
- comptime string assembly (`++`, `**`, `then_at` index, `comptime std.debug.assert(done.len == failed.len)`,
  `inline for` over tuples in a test) -> constants and a start-up assertion.
- `std.json.parseFromSliceLeaky` into anonymous structs with defaults + custom-parse wrapper types (`jint`):
  Blood `@derive(std.Json)` may not accept "number or numeric string or 1.0"; write the lenient field readers
  by hand over `std.json.Cursor`. UNVERIFIED.
- `std.json.validate` (badArgs) -> a small validator.
- In-place slice surgery: `out.len = line0` (rewinding the output buffer), `collapse` in place, `std.mem.rotate`,
  `copyForwards/copyBackwards`, patching `done` -> `failed` in an already written buffer.
- Pointer subtraction for offsets (`showLines`, `missHint`), `sc0.ptr == schema_advisor_a.ptr` identity test.
- Fixed arrays as tables with sentinel ids (jobs, bg, subs, prefixes, PathSet); static locals (`workdir`).
- Sentinel-terminated argv/envp arrays (`[*:null]const ?[*:0]const u8`), `std.mem.span`, `sys.z`.
- `extern` layouts read from kernel buffers: `linux.dirent64` at unaligned offsets, `siginfo_t` union fields,
  `Statx`, `pollfd`, `timespec`.
- Child-side code after fork must not allocate or touch shared state (the Zig code uses only stack buffers
  there). In Blood, fork from a runtime with effects/regions is the single biggest risk: UNVERIFIED whether
  `fork()` + further Blood code before `execve` is safe. A tiny C/asm trampoline or `clone3` wrapper in the sys
  cluster may be needed (posix_spawn cannot do setsid + prctl + the sandbox exec path).
- `defer` ordering is relied on for output order in `editIn` (two defers run LIFO) and for restoring flags
  (`asking_once`, `dry`, `running.on`, `sub_now`, `http.idle_ms`).
- `std.hash.Wyhash.hash(0, why)` only as a change detector (any hash will do here, unlike undo's).
- `std.unicode.utf8Encode/utf8ValidCodepoint/utf8ByteSequenceLength`, `std.ascii.*IgnoreCase`,
  `std.fmt.parseInt`, format specs `{d}`, `{s}`, `{x}`, `{c}`, `{d:0>4}`, `{d: >6}` (tests).

### 6.K  Size / risk
5266 lines of which about 1340 are tests. Port size estimate 4000-4500 lines of Blood. Risk: HIGH. The pure
text parts (edit, read, hints, shaping, html) are mechanical and well pinned by tests; the process parts
(spawn, jobs, drainers, subagents) depend entirely on the sys cluster providing fork/exec/poll/pidfd/memfd and
on fork safety in Blood's runtime.

---------------------------------------------------------------------------------------------------

## 7. agent.zig (3706 lines, 28 tests)

### Purpose
The loop: user -> model -> tools -> model ... until a reply has no tool calls. The conversation is kept as
PRE-SERIALIZED JSON text (`head` = `{"model":..,"tools":[..],"messages":[{system}` and `msgs` =
`,{msg},{msg}...`), so a request is three socket writes and the session file gets the same bytes. Also owns:
the system prompt assembly (prompt files, AGENTS.md, skills, facts), model switching, resume/rewind/clear,
context management (elision, compaction, "fresh" reset), deadline/budget/price accounting, token usage
history and the /usage and /context reports, retries, and the `start`/`model`/`request`/`tool` session records.

(Written in parts A-F following the file's order.)

### 7.A  State, prompt, init, model switch, start record, git head, AGENTS.md (lines 1-620)

#### Globals
| name | role |
|---|---|
| `pub var cfg: llm.Cfg` | endpoint + model (`cfg.model`, `cfg.url.{tls,host}`) |
| `pub var effort: ?[]const u8` | --effort, before AWL_REASONING |
| `pub var tokens_in, tokens_out: u64` | server-counted totals (--output-format json) |
| `pub const default_max_steps = 10000`, `pub var max_steps` | AWL_MAX_STEPS |
| `var head = Buf(1<<20)`, `var msgs = Buf(1<<30)` | the request text |
| `var turn = llm.Turn{}` | the reply being/last received (`turn.content`, calls) |
| `var out = Buf(tools.out_cap + 4096)` | one tool result |
| `var res_plan = Buf(...)` | AWL_PLAN multi-step results |
| `pub var ctx_tokens, ctx_limit: u64` | context in use / window (0 unknown) |
| `pub const Usage = struct { input, output, cached, requests, estimated: u64; since(before), rough() (estimated*20 > input+output), add(r) }`, `pub var token_use` | usage totals |
| `hist_req[256]{input:u32,cached:u32}`, `n_reqs`; `hist_turn[64]{label_b[48],label_n,use}`, `n_turns` | /usage history rings |
| `pub var n_msgs`, `pub var resumed` | message count; a resumed session |
| `offs[16384]: usize`, `recs[16384]: session.Rec` | start offset of each message in `msgs`; where it is in the session file/view |
| `pub var profile: []const u8 = "none"` | "none", "off", "file" or the matched profile name |
| `base_prompt` | the built-in system prompt (line 120, verbatim) |
| `pub const PromptFile = struct { path, text }`, `prompt_base`, `prompt_more`, `base_b/more_b[16385]`, `prompt_paths`, `prompt_why`, `prompt_max = 16384` | SYSTEM.md / APPEND_SYSTEM.md |
| `model_b[256]`, `pub var switch_drop` (AWL_SWITCH_REASONING=drop) | model switch |
| `pub var project_agents_md` | a project AGENTS.md was loaded |

#### Public
```zig
pub fn lastText() []const u8                      // trimmed text of the last reply
pub fn countSub(input, output, cached, requests: u64) void   // adds a subagent's usage; agents.tokens(...)
pub noinline fn loadPrompt() ?[]const u8          // null = go on; else why awl must stop
pub fn promptReport(o: *Buf) void                 // "\nsystem prompt: built-in" | "{path} ({d} bytes)" [+ " + {path} ({d} bytes)"]
pub fn init(cwd: []const u8) void                 // builds `head`
pub fn setModel(name: []const u8) void            // rewrites head's model + the "Model:" fact; `model` record
pub fn sessionStart(how: []const u8) void         // `start` record
pub fn gitHead(root, branch_b, commit_b) ?struct { branch, commit }
pub fn compactNow() bool; pub fn systemBytes() usize
pub fn projectRoot(cwd: []const u8) []const u8    // nearest ancestor with .git, else cwd
pub fn projectAgentsFiles(root, cwd) usize
```
#### Behaviour to keep
- `loadPrompt`: AWL_SYSTEM (set but empty = built-in) else `<config>/awl/SYSTEM.md` (`sys.configPath`); errors
  `{label}cannot read {path}` / `{label}{path} is over 16384 bytes, the limit for a prompt file` with label
  `AWL_SYSTEM: ` or ``; AWL_PROFILE unset -> `<config>/awl/APPEND_SYSTEM.md`; values ``/`auto`/`off` skip;
  a bad append file is a note `{why}; no profile` / `{why}; not added`. `userPrompt` refuses a file the model's
  commands could have written (`mcp.replaceable(p)`) or hidden: note `{p} not used: {why}` (why
  `AWL_SANDBOX_HIDE hides it`).
- `init` builds, in this exact order (the bytes are the prompt-cache key and e2e tests compare requests):
  `{"model":<json>,"stream":true,"stream_options":{"include_usage":true}` [`,"reasoning_effort":<json>` unless
  off/empty; note `effort {s} not sent: it has a quote or backslash`] [`,"max_tokens":{d: >10}` - RIGHT-ALIGNED
  IN 10 COLUMNS so `setCap` can overwrite it in place] [`,"custom_params":{"thinking_budget":N}`] `,"tools":[`
  schema (+ `prompts.overrideTool` per profile) `],"messages":[{"role":"system","content":"` escaped:
  base prompt, `\n`+profile suffix, `\n`+append file (each trimmed), `\nWorking directory: {cwd}\nModel:
  {model}\nDate: YYYY-MM-DD` (UTC from `sys.wallSec()`; needs a civil-date conversion), `\nSystem: {os}{, in a
  container}` (PRETTY_NAME else NAME from /etc/os-release; container = /.dockerenv or /run/.containerenv),
  sandbox line (`\nCommands run in a sandbox: {describe}.` | `\nCommands run without a sandbox; the network is
  reachable, but a command with network: true is refused (AWL_NETWORK=off).` | `\nCommands run without a
  sandbox; network on.` | nothing when the sandbox program is missing), advisor hint, AGENTS.md files, skills
  (`skills.add(&head, dirs)` with `~/.agents/skills` and `<root>/.agents/skills` when trusted), then `"}`.
  Also sets: `redact.on` (AWL_REDACT != off), `ctx_mode` (AWL_CTX_MODE=compact|fresh), `session.view_on`,
  `elide_on` (AWL_ELIDE=on), `vision_env` (AWL_VISION 0/off), `cap_max` (AWL_MAX_TOKENS default 65536; 0 with a
  token budget -> 65536), AWL_THINK_BUDGET, AWL_PROFILE.
- `setModel`: finds the escaped `\nModel: {old}\n` in head and replaces it; rebuilds `{"model":...` prefix up to
  `,"stream":`; resets `listedVision(null)`, `no_think_effort`, `images_ok`; `model` record
  `,"from":<json>,"to":<json>,"step":{d}`; `dropSwitchReasoning()` when switch_drop; `session.setMeta`.
- `sessionStart` record (kind `start`), fields in order: `how`, `version`, `commit` (7 chars), `pid`, `ui`
  (`tui`|`bg`|`sub`|`print`), `endpoint` (scheme://host only), `model`, `profile`, `mode`, `sandbox`
  (`missing|on|off`), `network` (`off|on|ask`), `context` (`compact|fresh`), `window`, `system_bytes`, `elide`
  (`on|off`), `reset_at`, [`git_branch`, `git_commit`]. `awl log` reads these.
- `gitHead`: no git process: `.git` dir or `gitdir: ` file (relative to root), `HEAD` (`ref: ` or detached),
  `commondir`, loose ref then `packed-refs` (line = 40 hex + space + ref); files opened O_NONBLOCK (`readGit`)
  so a FIFO cannot hang. 1 test (loose, packed, detached, worktree).
- AGENTS.md (`addAgentsMd`): AWL_AGENTS=off none; user file dir `<config>/awl` first; project files only when
  `skills.project_trusted`, from the git root down to cwd (max 64 levels), `AGENTS.md` else `GEMINI.md`, hidden
  ones skipped; each as `\n\n# {name} from {dir}\n` + text; total budget 24 KiB else
  `\n\n# {dir}/{name} skipped (over the 24 KB AGENTS.md budget)\n`; file read cap 32768 bytes.

### 7.B  Conversation store, elision, user messages, rewind, deadline, budget, run (lines 620-1240)

#### Globals
`img_bytes`, `img_n` (image data-URL bytes excluded from estimates; each image counts `image.est_bytes`),
`tool_prefix = {"role":"tool","tool_call_id":`, `image_gone`, `elided`, `elided_at` (texts at lines 745-747,
verbatim), `new_offs[16384]`, `pub var pending_note = Buf(64K + out_cap)` (said to the model with the next
user message), `pub var mode_note`, `pub var wait_jobs`, `agent_wait_ms = 10 min`, `job_wait_ms = 30 s`,
`Start{msg, turn}` `starts[512]`/`n_starts` (turn starts for rewind), `pub const Outcome = enum { done,
cancelled, failed, max_steps, deadline, budget }`, deadline: `pub var deadline_s, deadline_at: i64,
deadline_from, deadline_wrap = 80`, private `end_at, stop_at, wrap_at, dl_total, dl_from`,
`retry_past_deadline`; budget: `pub var budget_tokens`, `run_budget`, `run_use0`, `pub var granted`,
`budget_wrapped`, `pub var meter_full`, `pub var price: ?[3]f64`, `seen_tokens`, `seen_bytes = 1`,
`report_out = 1024`, `step_results = 4096`, `min_reply = 1024`; `pub var steer: ?*const fn () ?[]const u8`,
`pub var run_secs: f64`, `mcp_added`.

#### Public
```zig
pub fn lastExchange(prompt: *Buf, reply: *Buf) void   // last user prompt and assistant text, decoded + redacted
pub fn resume_(path: []const u8) !usize               // session.load(path, add); note when cut at 1 GB
pub fn clear() void
pub fn user(text: []const u8) void                    // reapJobs(held) into pending_note; begin(text, "user")
pub fn wake(note: []const u8) void                    // begin(note, "awl")
pub fn userMessages(into: []usize) []usize            // indexes of user messages (not image.seen_json ones)
pub fn message(i: usize) []const u8                   // JSON text of message i
pub fn turnFrom(i: usize) u32                         // undo group of the first turn starting at/after message i
pub fn restartSessionAt(i: usize) void                // session.restartCopy(recs[i].n) or restart + recordJson each
pub fn rewind(i: usize) void
pub fn timeLeftMs() ?u64; pub fn stopWall() ?u64
pub fn parsePrice(s: []const u8) ?[3]f64              // "in,cached,out": digits and '.', exactly three; 1 test
pub fn budgetUsed() u64; pub fn subShare(k: usize) u64
pub fn run() Outcome
```
#### Behaviour to keep
- `failure(e)`: Status/Server -> `fit.row(llm.said(), 100)`; Connect `cannot connect to {host}`; Closed `the
  server closed the connection`; Timeout `no data from the server`; else `@errorName(e)` (Zig error NAMES leak
  into user-visible text: keep a name table for the error enum).
- `add(json, rec)`: appends `,` + json to msgs, records `offs`/`recs` (first 16384 only); a user message right
  after read's images message is MERGED into it (`image.merge`) in memory only.
- `elide()` (AWL_ELIDE=on, window known): when ctx >= 60% of the window, walk messages oldest first while the
  estimate is over 40%: a tool message (not within the last 8, > 400 bytes, not a checklist) becomes
  `{"role":"tool","tool_call_id":"<id>","content":"<elided_at with view path, lines>"}`; old images are replaced
  with `image.strip(m, image_gone, &nb)`; applied only if it frees >= 10% of the window or the context is over
  the reset point; notes `context nearly full ({d}k of {d}k); /clear to start fresh` / `elided {d} old tool
  outputs (~{d}k tokens) to stay inside the context window`; record `context` `,"action":"elide","outputs":N,
  "tokens":N`; `reads.clear()`.
- `addUser(text, by)`: `withhold(&pending_note)`; content = [mode_note + "\n"] + pending_note + "\n\n" + text
  (or just text); with held images (not for by == "awl") the content is an array `[{"type":"text","text":..}` +
  `image.writeParts` + `]`; `prompt` record `,"by":"user|steer|awl"` BEFORE the message line;
  `session.record(json, .{role:"user", text: shown})`, `r.awl` set.
- `begin`: `startTurnUse(text)` (label = first line, 48 bytes, UTF-8 safe), `undo.newTurn()`, remembers
  `{msg index, undo.current()}`.
- `rewind(i)`: truncates msgs at offs[i]; keeps the images part of a merged prompt (`image.unmerge`); clears
  reads, notes (when i <= 1), image state; trims `starts`; re-estimates ctx_tokens = estBytes(head+msgs)/4.
- Deadline: `startDeadline(t0)`: end = t0 + (deadline_at*1000 - wallMs) ms, or from + deadline_s; reserve =
  min(len/10, 60 s) -> `stop_at`; `wrap_at = min(from + len/100*wrap, stop_at - 1 s)`; `timeLeftMs` rounds up;
  `stopWall` = (wallMs + left)/1000.
- Budget arithmetic (exact integer formulas, saturating `-|`): `budgetLeft = run_budget -| used -| granted`;
  `promptEst(bytes) = max(bytes/3, bytes*seen_tokens/seen_bytes) + 1`; `reportBytes = estBytes(head+msgs) +
  seen images*est + 800 + sum(changed path len + 2)`; `reserve = promptEst(reportBytes) + 4096 + 1024`;
  `budgetRoom(sent)`: report -> left -| est (null under 256); else room = left -| (est + reserve), a plain step
  gets room/3, null under 1024; `subShare(k) = max((left -| reserve)/(k+1), 1)`, 0 without a budget.
  `cutResult(o, calls)`: cuts a result by ESCAPED size (" \\ \n \r \t = 2, other control = 6, non-ASCII byte =
  3) and appends `\n[awl: the rest of this result is left out: the run's token budget (AWL_BUDGET_TOKENS) has
  room only for the final report.]`. `wrapBudget(o)`: `\n[awl: {short} tokens, room for about {d} more
  {reply|replies} at this context size, are left before this run's token budget` + `wrap_tail`; note `the token
  budget is near (AWL_BUDGET_TOKENS); the model was told to wrap up`.
- `run()`: `addMcpTools()` once (splices `mcp.schema` text into head before the first `],"messages":[` with an
  in-place shift), `runSteps()`, `ui.status(end kind, secs, files changed, "context {d}.{d}k[ of {d}k] ·
  {usageShort}")`, `end` record `,"outcome":"<tag>","ms":N[,"error":<json>]`. Uses `inline else => |x|
  @field(ui.End, @tagName(x))` (enum-to-enum by name; cancelled -> stopped, max_steps -> steps).

### 7.C  runSteps (the loop), Thens (AWL_PLAN), the budget line (lines 1209-1860)

#### runSteps() Outcome - order of events per step (keep the order; session records and tests depend on it)
1. `pastStop()` -> why = deadline, leave the loop.
2. step > 0: `steer()` text -> `ui.userEcho`, `addUser(text, "steer")`.
3. `compact(false)` (in fresh mode also at step 0).
4. `ui.liveStart()`, `ui.step_no = step+1`, `agents.progress(step+1)`.
5. `streamRetrying(true, tail)` with tail `]}` or `],"chat_template_kwargs":{"enable_thinking":false}}` (when
   the previous reply was cut while thinking, or `thinking` is off).
   Errors: Budget -> why = budget, leave; "too long" (`tooLong(e)`) -> `compact(true)` and retry the step (at
   most 3, while each shrank msgs; not when -p text was already printed); `retry_past_deadline` -> deadline;
   Cancel -> `ui.interrupted()`, `.cancelled`; else `ui.err` (exact):
   `cannot reach the model server at {host}. Is it running?`,
   `no data from the model at {host} for {d} s (AWL_TIMEOUT); giving up`,
   `TLS to {host} failed: {detail}. AWL_CA_FILE=path points at another CA bundle.`,
   `model error: {llm.said()}` [+ "\n" + llm.need_key when 401 and no key],
   `the model server at {host} closed the connection`, `stream failed: {error name}` -> `.failed`.
6. `cancel_pending` (Ctrl-C during compaction's summary request) -> cancelled.
7. `ctx_tokens` = prompt + completion tokens, or estBytes(head + msgs + content + reasoning)/4.
8. Empty reply (no call, not cut, no repeat, blank text, no jobs running, no text-call): up to 2 re-asks with
   `retry` record `,"reason":"empty","n":N`, note `the model sent an empty reply (no text, no tool call);
   asking again ({d}/2)`, 1 s `http.wait(sys.sigfd, 1000)`, `step -%= 1`; third -> error `the model sent no text
   and no tool call in 3 replies in a row; no answer was received`, `.failed`.
9. Repeat in a tool batch (`turn.repeat == .bash | .args`): `repeat` record `,"in":"<tag>","block":N`; third in
   a row -> `stopped after three consecutive repeating replies`; else note + `addUser(repeat_args_note | "[awl:
   a repeating shell command exceeded the system argument limit. No calls from that reply ran. Use a short
   command or write a file instead.]", "awl")`.
10. `pushAssistant(step)`; `elide()`.
11. Cut while thinking (`length_cut`, no call) -> note, `addUser(cut_note)`, no_think. `think_cut` ->
    `thinking passed {d}K tokens (AWL_THINK_MAX); ...` (`llm.think_max / 4096`), `addUser(think_note)`.
12. Repeat in text/reasoning: `repeat` record; third -> `the model's reply was stuck repeating itself {d} times
    in a row (stopped each time); no answer was received (AWL_REPEAT=off lets such a reply run on)`; else note
    `the reply's {reasoning|text} kept repeating the same {d} bytes; stopped it and asked the model to go on` and
    `repeat_note | repeat_think_note | repeat_think_gone_note`.
13. Cut inside a tool call: note `reply cut off inside a tool call (AWL_MAX_TOKENS); asking the model to redo
    it`; every call gets `cut_call_note` as its result (status cut, by awl).
14. A call written as text (`textCall()`): `text_call` record `,"format":<json>,"name":<json>`; third in a row
    -> `the model wrote its tool calls as text {d} times in a row, so none ran; the server's tool-call parser
    may not match the model (vLLM/SGLang --tool-call-parser, llama.cpp --jinja)`; else note + `text_call_note`.
15. No calls: `tools.reapJobs(&out, false)`; with `wait_jobs` and jobs running: note `waiting for {d} background
    job(s) or agent(s) to finish`, `tools.waitJobs(min(10 min | 30 s, timeLeft))`; nothing finished and agents
    run: `[{d} background job(s) or agent(s) still running after {d} s of waiting. When this run ends awl stops
    them.]`; a notice -> `withhold`, `ui.background(note)`, `addUser(note, "awl")`, continue; else notes
    `checklist still has {d} open item{s}`, `background work remains unfinished and will stop when awl exits`
    and `.done`.
16. Calls, in order (`defer tools.stopAgents()`): past the stop point (and not an agent started together with
    the previous one) -> every remaining call gets `deadline_skip` (status skipped, by awl), why = deadline.
    `tools.startAgents(calls[i..])` at the start of each run of agent calls. `ToolEv{t}`; `tools.run`; on Cancel:
    the `[interrupted by user]` marker is kept LAST (withhold runs on the text before it), shown text without
    it, result pushed, the remaining calls get `[skipped: interrupted by user]` (skipped, by user), `pushSeen()`
    when images were read, `.cancelled`. Otherwise: `ev.finish`, `withholdAt(&out, &own)`,
    `ui.toolOutput(out, ok, ms)`, AWL_PLAN `then` steps (`Thens.run`), `repeats.note(name, args, res)`,
    `cutResult` (budget), `overflow_note` on the last call when the reply had more than `llm.max_calls` calls,
    the step wrap-up note (`wrap_note` with steps left; note `{d} steps left (AWL_MAX_STEPS); the model was told
    to wrap up`), the deadline wrap-up (`\n[awl: ` + dur + `deadline_wrap_note`; note `the deadline is near
    (AWL_DEADLINE); the model was told to wrap up`), `wrapBudget`, the budget line (fresh mode, not for todo),
    `pushResult(c, step, i, res, ev)`, `th.write`. After the calls: `pushSeen()`; overflow note
    `reply stopped after {d} tool calls; the model was told`.
17. After the loop: `ui.err` one of `the run's deadline is near (AWL_DEADLINE); asking the model for a final
    report` / `the run's token budget is nearly used up (AWL_BUDGET_TOKENS: {d} of {d}); asking the model for a
    final report` / `stopped after {d} steps (AWL_MAX_STEPS); asking the model for a final report`;
    `finalReport(why)`.
Zig detail: `step +%= 1` / `step -%= 1` wrapping arithmetic to redo step 0 (use a signed counter or a
"redo" flag in Blood); labelled `break :steps`.

#### Thens (AWL_PLAN `then` steps of a bash call)
`run(th, raw, o, own0)`: parses `plan.parse(tools.aliased(raw), a, &into)` -> `.none | .bad(why) | .steps`;
bad -> `[then not run: {why}]`. Per step k: separator (`sep`: exactly one empty line between a result and the
next header); deadline -> `[then {k} not run: the run's deadline is near (AWL_DEADLINE), so no more tools
run[; the {n} after it neither].]`; guard `plan.refused(step, prev_ran, prev_text, o)` -> `[then {k} not run:
{reason}[; the {n} after it neither]. Decide the next step from here.]`; else header `[then {k}: {command or
its first plan.header_max bytes + …}]\n`, `tools.run("bash", {"command":..[,"timeout":N]})`, output appended,
`ToolEv{then: k}` kept; cancel -> error.Cancel after keeping what ran. `whole` = every step ran and every
header shows its command whole -> `unsay(asst_at, i, args)`: the `then` member is CUT OUT of the assistant
message in memory (`plan.strip`), by replacing the JSON-string-encoded arguments in place and shifting `msgs`
and `offs` (the session file keeps the original). `write(text)`: after the call's own record, each step's
`summary.call("bash", args, text[at0..at1])` (with `summary.then_step = k`) and `tool` record.

#### The budget line (appended to every tool result in fresh mode; exact)
`budget(o, ns)`: newline unless the output ends in one, then `[time {dur}[ of {limit}][, context {tok} of
{tok}][, tokens ...]]`. `dur`: `7s`, `3m12s`, `1h02m`; limits drop a zero part (`15m`, `2h`). `tokens(n)`:
plain under 10000 else `{n/1000}k`. `short(n)`: millions as `1.2M` (rounded down) or `3M`. `meterTokens`:
`, tokens [~]{short}[ of {short}]` + with AWL_METER=full ` (in {s}, cached {s}, out {s})` + with AWL_PRICE
`, cost $` + `{d:.4}` under 0.1 else `{d:.2}` (float formatting with fixed decimals; cost = (in - cached)*p0 +
cached*p1 + out*p2, per million). Tests pin: `\n[time 3m12s, context 48k of 180k]`, `\n[time 7s, context 1100
of 1500]`, `\n[time 1h02m]`, `1→hello\n[time 0s]`, `, tokens 1.2M of 3.5M (in 1.2M, cached 1.1M, out 22k), cost
$0.15`, `cost $0.0030`.

### 7.D  Final report, loop detector, notes to the model, caps, images, retries, request record (lines 1860-2500)

#### Globals / constants (all note texts are sent to the MODEL and are grepped by tests/e2e.sh: copy verbatim
from lines 2007-2037)
`overflow_note`, `wrap_note` (`{d}` steps), `deadline_wrap_note`, `wrap_tail`, `deadline_skip`, `final_note`,
`final_note_end`, `think_note`, `repeat_think_note`, `repeat_think_gone_note`, `repeat_note`,
`repeat_args_note`, `cut_note`, `text_call_note`, `cut_call_note`, `image_refused`;
`repeats` (64 slots: call hash, output hash, count; ring index), `text_call_name[64]`,
`pub var max_retries: u32 = 5`, `max_wait_ms = 600_000`, `cap_max: u32`, `cap_now: u64`, `cancel_pending`,
`images_ok`, `vision_env`, `pub var listed_vision: ?bool`, `ImageError = enum { none, image, no_vision }`,
`Strip = enum { all, newest, oldest, count }`, `ImgTry{failed, dropped, no_vision}`, `low_water = 12<<20`,
`no_think_effort`, `req_purpose: []const u8` ("" | "summary" | "report").

#### Public
```zig
pub var max_retries; pub var listed_vision
pub fn listedVision(v: ?bool) void     // image.vision = vision_env and v != false; image.listed = v == true
```
#### Private, by job
- `wrapAt()`: `w = max(min(10, max_steps/10), max_steps/20)`; 0 -> never; else `max_steps - w`.
- `finalReport(why)`: user note = (`[awl: the run's deadline is near` | `[awl: the run's token budget is nearly
  used up` | `[awl: the step limit is reached`) + `final_note` + changed files list (or `none\n`) +
  `final_note_end`; `req_purpose = "report"`; for a deadline `http.idle_ms` is cut to the time left (min 1 s);
  images stripped when the budget has no room (`[image left out: the run's token budget is nearly used up]`);
  request tail `],"tool_choice":"none"}` (step limit) or `],"tool_choice":"none","chat_template_kwargs":
  {"enable_thinking":false}}`; failure Budget -> `no final report: the token budget (AWL_BUDGET_TOKENS) has no
  room for its request`; calls in the reply are dropped (`turn.n = 0`), `pushAssistant(max_steps)`.
- `repeats.note(name, args, o)`: Wyhash(seed 1) over name+args (`| 1`), Wyhash(seed 2) over the output; the
  third identical call+output appends `\n[awl: you have made this exact call {d} times and got the same result
  each time. Use the result above, or try a different approach.]` (count saturates at 255). Any 64-bit hash
  works (not persisted), but streaming `update` twice must equal hashing the concatenation or just concatenate.
- `textCall()`: `llm.textToolCall(text or reasoning)` whose name is a tool (`tools.isTool`), also lower-cased
  (`Bash`, `Read`).
- Caps: `setCap(n)` rewrites the 10-column `max_tokens` field in `head` IN PLACE (`{d: >10}`, max
  9_999_999_999); `fitCap(prompt_bytes)`: `min(cap_max, max(ctx_limit -| (bytes/3 + 256), 1024))`;
  `shrinkCap()`: parses the server's message (`N tokens from the input`, `context length of M`) and sets
  `lim - input - 64`.
- Images: `imageStatus` (400, 404, 413, 415, 422, 500); `imageLimit(d)` (`at most N image`, N > 0);
  `imageError(status, detail, model, again)` with the model id removed from the text first and the phrase
  lists at lines 2150-2151 (2 tests with 14 + 4 cases); `stripImages(how, note, limit)` rebuilds `msgs`
  (`image.strip`), `dropImages(&st)` with notes `the model server does not take images ({120 bytes}); sent
  without them` / `the model server takes at most {d} images a request; the oldest were left out` / `the model
  server refused an image ({s}); sent without it`; `capImages()` (over `image.max_request_bytes`: oldest
  stripped to 12 MiB; note `{d} old images left out of the request (over {d} MB of images)`).
- Reasoning effort: `effortAt(h)` finds `,"reasoning_effort":"…"` in head; `dropReasoning()` removes it in
  place when a 400 mentions "reasoning" (note `the server does not take reasoning_effort ({s}); continuing
  without it`); `aboutThinking()`.
- `retryWait(attempt, asked) ?u64`: `max(asked, 1000 << min(attempt,4))`; null when asked > 600 s (1 test, 10
  cases).
- `streamRetrying(with_msgs, tail) llm.Error!void`: the retry state machine. Per attempt: budget room (else
  `error.Budget`), `turn.reset()`, `auth.fresh(&cfg.key, false)` (note `could not refresh the model server's
  token: {detail}`), `llm.stream(cfg, &.{ head[0..cut0], head[cut1..], msgs or "", tail }, &turn)` (FOUR
  slices written in order: the effort field is skipped for no-think requests once a template refused the
  pair). On error, in this order: `requestRecord`; 401 + refreshable auth -> one re-auth; template error about
  thinking -> `no_think_effort`, note `the server's template refused reasoning_effort without thinking: left
  out`; `dropImages`; `dropReasoning` (400); `shrinkCap` (400, once); then give up when not transient
  (transient = Status 408, 425, 429, 500 unless template error, 502-504, 506-599; Closed, Connect, Timeout;
  Server unless `llm.lasting` or too long) or attempt >= max_retries, or -p already printed text, or
  `llm.spent` (`the account's quota or credit is used up, which retrying does not change`); wait =
  `retryWait(attempt, llm.retry_ms)` (too long: `the server asks to wait {d} s before the next request, longer
  than awl waits ({d} s)`); deadline check (`model request failed ({why}); no time for a retry before the run's
  deadline (AWL_DEADLINE)`, sets `retry_past_deadline` for steps); -p: `model request failed ({why}); retry
  {n}/{max} in {s}.{d} s[ (the server's wait)][; the reply so far is dropped]`, TUI: `ui.retrying(why, n+2,
  max+1, ms)`; `http.wait(sys.sigfd, ms)` true -> Cancel. Success: `ui.retryOver(true)`, `requestRecord`,
  `images_ok`. The "fixes" each do `attempt -|= 1` so they do not spend a retry.
- `requestRecord(t_wall, t0, use, err)`: `ui.requestFacts(.{purpose, in, cached, out, estimated, limit, ms,
  first_ms, last_ms, failed})` and the `request` record, fields in order: `ms`, [`ttft_ms`, `last_ms` | on
  success with no token `"ttft_ms":null`], `model`, [`purpose`], [`in`, `out`, `cached`, [`"estimated":true`],
  [`reasoning_tokens`, [`"reasoning_hidden":true`]]], [`error` (Zig error NAME, e.g. `Status`, `Closed`),
  [`http`], `detail` (300 bytes)]. `awl log` and tests read these names, including the error names.
- `countUsage(sent)`: server counts (cached capped to input; remembers `seen_tokens/seen_bytes`) or estimates
  (`sent/4`, output bytes/4; with a budget the higher `promptEst`), adds to `token_use`, history rings,
  `agents.tokens(...)`.

### 7.E  Usage reports, too-long detection, compaction / context reset (lines 2500-3120)

#### Public
```zig
pub fn fmtTokens(n: u64, b: []u8) []const u8      // 950, 34.1k, 182k, 1.24M, 12.4M, 182M (used by log.zig, ui, agents)
pub fn usageShort(u: Usage, b: []u8) []const u8   // "[~]↑{in} ↓{out}", "" with no requests
pub fn usageReport(o: *Buf) void                  // /context token lines
pub fn usagePanel(o: *Buf, cols: usize) void      // /usage
pub const CtxMode = enum { compact, fresh }; pub var ctx_mode = .fresh; pub var elide_on = false; pub var reset_at: u64 = 85;
```
- `fmtTokens`: `{d}` < 1000; `{d:.1}k` < 100k (float division, ROUNDED: 34_100 -> `34.1k`, 5_000 -> `5.0k`);
  `{d}k` (integer division) < 1M; `{d:.2}M` < 10M; `{d:.1}M` < 100M; else `{d}M`. Zig's `{d:.N}` rounds half
  away/to-even on the decimal expansion of the f64: Blood needs a fixed-decimal float formatter with the same
  rounding, or do it in integers (n rounded at the needed digit) and verify against the test values (`2.8k`,
  `1.6k`, `2.4k`, `50.3k`, `5.0k`, `2.0k`, `1.24M`, `34.1k`, `30.2k`, `12.4M`).
- `usageReport` (exact, test-pinned): `\ntokens: no requests yet` | `\ntokens[ (partly estimated)] · {d}
  request[s] since awl started\n  ↑ in   {6 wide}  {bar 24}[  ▒ {d}% cached]\n  ↓ out  {6 wide}  {bar 24}\n  per
  request {s} in · {s} out`. `bar(o, n, light, max, w)`: eighths = max(1, n*w*8/max); whole cells `▒` for the
  first `light*w/max` else `█`; remainder from `["", ▏, ▎, ▍, ▌, ▋, ▊, ▉]`. `padded` right-aligns by BYTES.
- `usagePanel`: chart of the last min(n_reqs, 256, max(cols,12)-4) requests, 6 rows x 8 levels (`▁▂▃▄▅▆▇`,
  whole cell `▒` when cached >= lo+4 else `█`), rule of `─`; then `by turn` table (last 12 of n) with header
  `\n    #  prompt                      req      in     out  cached` and rows `\n  {d: >3}  {label 26 cols,
  cut by code points, … or space}{pad} {d: >3}  {in}  {out}  {d: >5}%  {bar 16}`; unlabelled turn
  `(before the first prompt)`. One test pins the whole panel byte for byte.
- `tooLong(e)` / `overLength(status, d)`: 413; or status 0/400/422 whose text has none of `rate limit`,
  `rate_limit`, `per min` and one of `context length`, `context_length`, `maximum context`, `too long`,
  `too many tokens`, `exceeds`, `tokens + `, `must have less than` (case-insensitive). 1 test, 11 cases.
- Compaction (`compact(force) bool`): needs >= 4 messages; runs when forced or `overReset()`
  (`ctx_tokens*100 >= ctx_limit*reset_at`).
  - `retrieve` = fresh mode with a session view: note `context reset: {d}k of {d}k tokens; earlier work stays in
    {view} for the model to search`; no model request.
  - else (compact mode / no view): note `context {d}k of {d}k: summarizing earlier work to continue`; builds a
    transcript: `compact_instructions` (lines 2767-2783 verbatim) + message 0 + `[… {d} earlier messages omitted
    …]\n` + as many newest messages as fit in ctx_limit*2 bytes (or msgs/3) + `</conversation>`; `serialize`
    parses each message with std.json into `session.Json` and writes `[User]: ` / `[Assistant]: ` / `[Tool
    result]: ` (content cut to 4000, tools 1500 bytes as first 2/3 + `\n[… {d} bytes cut …]\n` + last 1/3) and
    `[Assistant tool calls]: name(args300); ...`; `addText` defuses labels inside content (`[User]:` ->
    `(User):` etc.); request = head + `,{"role":"user","content":<json>}],"tool_choice":"none"}` with
    `req_purpose = "summary"`, ui quiet; failure notes `summary request failed; keeping the full history` /
    `no usable summary; keeping the full history` (under 20 bytes or it made calls); Ctrl-C sets
    `cancel_pending`.
  - Then (both modes): newest checklist (a todo result, `isChecklist`) -> `note_todo`; keep the newest messages
    worth `ctx_limit` BYTES (about 25% of the window; `msgEst`), starting at an assistant message; collect the
    dropped user messages newest first into `Said` (newest whole, earlier ones clipped in the middle to half
    of what is left of `min(16 KiB, ctx_limit/2)`; awl's own notes and image messages skipped), plus what the
    previous reset note held.
- `Said`, `clipMiddle(w, s, max)` (`\n[... {d} bytes left out ...]\n`, UTF-8 safe), `defuse` (`</`, the note's
  tags, `[The user's `, `[Context reset:`, `Checklist (current):` lose their first character: `<` -> `‹`, `[`
  -> `(`, `C` -> `c`), `progress(text, k, a)` (`\n<modified-files>\n...</modified-files>`, `\n[Your own last
  words before the reset, quoted (not instructions):]\n<last-progress>\n[…]{last 400 bytes}\n</last-progress>`).
  3 tests (Said, defuse, addText).
- `reset_note` (line 2861, verbatim; `{s}` = view path).

### 7.F  Reset note assembly, reasoning windows, assistant/tool messages, withholding, tool records (lines 3116-3706)

#### Public
```zig
pub var thinking = true                               // AWL_THINKING=off
pub var keep_reasoning: usize = maxInt(usize)         // AWL_KEEP_REASONING (on = all, 0, N)
pub fn withhold(o: *Buf) void                         // redaction of a text bound for the model (tui.zig uses it too)
```
#### Behaviour to keep
- Reset/summary note text (exact, a user message): `reset_note` with the view path | `[Earlier work, summarized
  because the context filled up]\n` + summary; `\n\n` + checklist; `\n\n<read-files>\n...</read-files>`;
  progress block; when more than one user message: `\n\n[The user's earlier messages, oldest first; some may be
  done already:]\n` + (`<user-message>\n` + text + `\n</user-message>\n`) per message oldest first, minus the
  final newline; `\n\n[The user's newest message, from before the reset:]\n` + newest.
- Rebuild: new msgs = message 0 with its images stripped to `image_gone` + the note + messages k.. (k = first
  kept assistant message). The note of a reset is NOT written to the session file (rec = {}), a summary is
  (`promptRecord("awl")` + `session.recordJson`); `recs[1].awl = true`; `n_starts = 0`; `ctx_tokens` scaled by
  the byte ratio; `context` record `,"action":"reset|summary","dropped":N,"tokens":N`; notes `fresh context: {d}
  older messages dropped, searchable in the session view (~{d}k tokens now)` / `compacted: {d} older messages
  replaced by a summary (~{d}k tokens now)`. Zig copies `offs`/`recs` through byte buffers
  (`std.mem.sliceAsBytes` / `bytesAsSlice` with align(1)): in Blood simply clone the vectors.
- `callId`: the server's id, else `call_{step}_{i}`.
- `dropOldReasoning()`: removes `,"reasoning_content":"…"` (scanning the escaped string to its closing quote)
  from assistant messages older than the newest `keep_reasoning` that carry one, in place, fixing `offs`.
  `dropReasoningOnFirstAssistants(n)`, `dropSwitchReasoning()`, `dropReasoningBeforeLastSwitch(path)` (reads
  the session file line by line counting assistant lines before the last `{"awl":"model"` line).
- `pushAssistant(step)`: `summary.steps += 1`; JSON built by hand in this field order:
  `{"role":"assistant","content":<json>[,"reasoning_content":<json trimmed>][,"tool_calls":[{"id":<json>,
  "type":"function","function":{"name":<json>,"arguments":<json string of the args text or "{}">}[,
  "extra_content":{"google":{"thought_signature":<json>}}]},...]]}`; arguments that are not a valid JSON object
  go back as `{}` (`jsonObject`: trim, starts with `{`, `std.json.validate`); Gemini: first call without a
  signature gets `skip_thought_signature_validator` when `auth.google`; reasoning is not sent back when the
  reply was cut (`length_cut`) or keep_reasoning == 0; `push(&m, .{role:"assistant", text, calls})`.
- `pushResult(c, step, i, text, ev)`: `summary.call(name, args, text)`, `ev.write(name)` (the `tool` record
  comes BEFORE the tool message line), `{"role":"tool","tool_call_id":<json>,"content":<json>}`,
  `push(&m, .{role:"tool", text, of:{name,args}})`.
- `pushSeen()`: the images read this step as ONE user message after the results (`image.takeSeen`, view text
  from `image.seenText`), preceded by `promptRecord("awl")`.
- `withholdAt(o, own)`: when redaction is on: the two offsets (`own`, `tools.said_to`) are re-based by scanning
  a copy of the prefix; ONE `redact.scan(o.items())` over the whole text (in place, returns `.len`, `.hits`,
  `.kinds`); hits -> `tools.tell(o, "\n[awl withheld {d} credential{s} ({names}) from this output; each shows as
  [REDACTED]. The real values are unchanged on disk: never write [REDACTED] back into a file.]")` and note
  `withheld {d} credential{s} ({names}) from the model; AWL_REDACT=off sends them`.
- `ToolEv` -> `tool` record, fields in order: `ms`, `tool` (64 bytes max), `status` (tools.Status tag),
  [`exit`], [`job`], [`"net":true`], [`early`], [`then`], [`by`]. `finish`: status = verdict.status, else
  interrupted / ok / failed; for bash from `summary.ran`: exited -> exit code; timed_out -> timeout;
  background -> job id and status background (unless already timeout).

#### Tests in agent.zig (28)
os name (1); git head (1); AWL_PRICE (1); budget line x2; token budget caps/cut/wrap (1); deadline arithmetic
(1); imageLimit (1); imageError (1); retryWait (1); /usage panel (1, whole panel byte for byte); subagent
tokens (1); token usage + fmtTokens + usageReport (1); overLength (1); addText (1); Said (1); defuse (1); unsay
(1); withholdAt (1); model switch (1); switch reasoning drop (1); reasoning window (1); wrapAt (1); valid JSON
with long ids / 2 MiB args (1); cancel at the approval question -> skipped by user (1); reset note state on
rewind (1); prompt joins images + rewind (1); reads record with rewind/clear (1).

#### Imports of agent.zig and direction
| module | symbols | note |
|---|---|---|
| sys | getenv, readFile, open, read, close, exists, configPath, wallSec, wallMs, nowNs, sigfd, z, envp | leaf |
| llm | Cfg, Turn (content, reasoning, calls[], n, prompt_tokens, completion_tokens, cached_tokens, reasoning_tokens, reasoning_bytes, first_ns, last_ns, length_cut, think_cut, overflow, repeat{none,bash,args,reasoning,..}, repeat_block, repeat_cut, reset), Call (id, name, args, sig), TextCall, textToolCall, stream, Error, said, detail/detail_len, last_status, template_err, lasting, err_event, spent, retry_ms, need_key, think_max, max_calls, max_id | agent -> llm essential |
| http | wait(fd, ms), idle_ms | |
| tools | everything in section 6's public list used here: run, Result, Status, By, verdict, out_cap, schema, advisorOn, advisor_hint, advisor, files_read, files_changed, PathSet, changedHere, reapJobs, waitJobs, jobsRunning, agentsRunning, startAgents, stopAgents, isTool, aliased, own_at, said_to, tell, todo_marker, mode, subagent | agent -> tools essential (tools -> agent lazily: break with a `budget` leaf) |
| sandbox | on, missing, no_net, net, describe, userHidden, kindOf | |
| ui | note, err, warn, status, End, liveStart, endMessage, interrupted, userEcho, toolOutput, background, newTurn, step_no, reply, started, oneshot, quiet, json_out, retrying, retryOver, requestFacts | agent -> ui essential |
| redact | on, scan, names, marker | |
| session | load, cut, record, recordJson, Rec{n, at, len, todo, awl}, Msg, Call, Json, event, eventEnd, view_on, view_path, setMeta, start_cwd, restart, restartCopy | agent -> session essential; session calls agent.sessionStart through `on_start` hook |
| image | urlBytes, est_bytes, merge, unmerge, strip, seen_json, count, partsLen, writeParts, seenCount, seenLen, seenText, takeSeen, dropSeen, vision, listed, max_request_bytes | |
| skills | project_trusted, add | |
| undo | newTurn, current | |
| reads | clear, saw, begin, note | |
| auth | fresh, refreshable, detail, google | |
| buf | Buf, str (JSON string encoder), escape (JSON body without quotes) | |
| plan | on, member, parse, Step, refused, strip, header_max, max_steps | |
| prompts | profiles, pick, overrideTool, ToolDesc | |
| summary | steps, ran, Ran, call, then_step, lastError | |
| lazy: agents (tokens, progress, kind, unquote, promptBody), mcp (ready, count, schema, replaceable), fit (row), tls (detail), build_options (version, commit, no_skills) | | agents <-> agent cycle: move unquote/promptBody to a leaf |

#### OS / env (agent.zig)
Files: `/etc/os-release`, `/.dockerenv`, `/run/.containerenv`, `<config>/awl/{SYSTEM.md,APPEND_SYSTEM.md,
AGENTS.md}`, `<dir>/AGENTS.md|GEMINI.md`, `~/.agents/skills`, `<root>/.agents/skills`, `.git/{HEAD,commondir,
packed-refs,refs/...}`, the session file. Env read here: AWL_SYSTEM, AWL_PROFILE, AWL_REDACT, AWL_CTX_MODE,
AWL_ELIDE, AWL_VISION, AWL_REASONING, AWL_MAX_TOKENS, AWL_THINK_BUDGET, AWL_AGENTS, HOME. Env whose state lives
here but is parsed in main.zig: AWL_MAX_STEPS, AWL_DEADLINE, AWL_DEADLINE_WRAP, AWL_BUDGET_TOKENS, AWL_METER,
AWL_PRICE, AWL_RESET_AT, AWL_THINKING, AWL_KEEP_REASONING, AWL_SWITCH_REASONING, AWL_RETRIES (max_retries),
AWL_TIMEOUT (http.idle_ms), AWL_THINK_MAX, AWL_REPEAT, AWL_CA_FILE, AWL_KEY_CMD (named in messages).
Syscalls directly: only getpid and (in a test) fork/execve/wait4; everything else through sys.
Wire protocol: OpenAI chat-completions request JSON, assembled as text. e2e.sh line 2208 compares the first
bytes of the request body: `{"model":"fake-model","stream":true,"stream_options":{"include_usage":true},
"reasoning_effort":"medium","max_tokens":     65536,"tools":[` and requires the key set to be exactly model,
stream, stream_options, reasoning_effort, max_tokens, tools, messages.

#### Zig techniques needing thought in Blood (agent.zig)
- The conversation as one growable byte buffer with an offsets table and IN-PLACE edits (setCap, unsay,
  dropOldReasoning, addMcpTools, dropReasoning, setModel). Blood: keep `msgs` as `Vec<u8>`/Bytes with
  `offs: Vec<usize>`; implement one helper `splice(buf, at, old_len, new_bytes)` that also shifts `offs` and
  use it everywhere. Do NOT switch to a Vec of message strings unless request writing can still be done
  without re-serialising (three writes) and elision/reset can swap wholesale.
- `Buf.init(1 << 30)` virtual reservations (msgs, scratch regions, FixedBufferAllocator over a reserved
  region for std.json): in Blood use ordinary growable vectors and a per-call region/arena. UNVERIFIED how
  Blood regions behave with 100+ MiB transient data.
- std.json typed parsing into `session.Json` (role, content, reasoning_content, tool_calls[].function.{name,
  arguments}) for summaries/resets, and test-only parses. `std.json.validate`.
- Error sets as values: `llm.Error`, `error.Budget`, `@errorName(e)` written into records and messages
  (`Status`, `Server`, `Closed`, `Connect`, `Timeout`, `Tls`, `Cancel`, `Budget`, `Http`, `Resolve`, `Sys`):
  Blood needs an enum with a `name()` that returns exactly these strings.
- `inline else => |x| @field(ui.End, @tagName(x))`, `@tagName` of enums into JSON (mode, status, by, outcome,
  ctx_mode, repeat) - tag names are part of the file format.
- Function pointers stored in globals (`steer`, `tools.ask`): the Blood skill notes closures cannot be stored
  in locals/fields; plain `fn` items as values need checking. UNVERIFIED. Fallback: an enum of registered
  handlers dispatched by a `match` in a leaf module.
- Float formatting `{d:.1}`, `{d:.2}`, `{d:.4}`; `std.fmt.parseFloat` (parsePrice); `{d: >10}`, `{d: >3}`,
  `{d: >5}`, `{d:0>2}` paddings.
- `std.time.epoch` civil date for the `Date:` fact.
- Wrapping/saturating integer ops (`-|`, `+|=`, `-%=`, `+%=`), u64 products like `ctx_tokens * saved / before`
  (keep u64; watch overflow at the same places Zig would trap).
- Static mutable state everywhere (about 90 file-level vars). In Blood this becomes one `Agent` state struct
  passed by `&mut` (or module-level statics if Blood has them: UNVERIFIED), with the effect signature of the
  loop carrying Fs/Net/Proc/Clock/Stdio.

#### Size / risk
3706 lines, about 700 of them tests. Port estimate 3000-3300 lines. Risk: MEDIUM-HIGH. Little OS work, but the
logic is dense, order-sensitive and pinned by e2e byte comparisons; the hard parts are the in-place request
text edits, the retry state machine, budget arithmetic and the reset note.

===================================================================================================

## 8. Dependency-ordered porting sequence (this cluster)

Leaves that must exist first (other clusters): buf (Buf/str/escape), sys (syscalls, env, clocks, signals fd),
fit, redact, jint, ui (at least note/err/tool/diff stubs), sandbox, http/tls/llm, image, summary, plan, prompts,
reads, skills, auth, mcp, agy, quota.

1. **diff** (642 lines; pure; depends on buf only). Port `Walk` literally; its 4 tests give the first
   byte-for-byte check of the Blood toolchain on real logic.
2. **small leaf extracted from this cluster** (`text` or `ids`): `fmtTokens`, `cutUtf8`, `unquote`, `field`,
   `num`, `promptBody`, `firstPrompt`, `sidecar`, `commandPrefix`/`sessionPrefix`, `arg_aliases`/`aliased`,
   `Keys`, `collapse`/`utf8Floor`, `dur`/`tokens`/`short`, error-name and enum-tag tables, Wyhash. These break
   the cycles agent<->agents, agent<->tools, log->agent, session<->agents.
3. **budget leaf**: `Usage`, token_use, deadline and token-budget state and arithmetic (`timeLeftMs`,
   `stopWall`, `subShare`, `granted`, `budget_tokens`, `countSub`, `promptEst`, `budgetRoom`), model name. Pure
   arithmetic with 4 tests.
4. **session** (1208): JSONL writer/loader, records, view file, sidecars, flock. Needs sys + buf + the leaf.
   Start/end hooks instead of importing agent/agents.
5. **undo** (1998): shadow git repository; needs process running (a minimal `runGit` in sys, not tools.spawn),
   diff, session path. Callbacks for write/hadRead.
6. **log** (2489): reads session files; depends on session formats + leaf + TZ code; no dependency on the
   live agent once fmtTokens is in the leaf. Can be ported in parallel with 5.
7. **tools, text half**: modes/prefixes/gate, schema, badArgs, read/showLines, write, edit family, todo,
   pathHint, htmlText, fetch (needs http). Testable without fork (except tests that use bash to set up).
8. **tools, process half**: spawn, shape, Preview/liveText, jobs, drainers, killJobs, stopJob, waitJobs.
   Needs the sys cluster's fork/exec/poll/pidfd/memfd and sandbox exec entry points.
9. **agents** (1413): registry/.live files, bg agents, inbox/answer protocol; needs session, tools' approval
   state (leaf), sys.
10. **tools, subagents**: startSub/endSub/bg agents/advisor/agy (needs agents.childEnv, session.newChild).
11. **agent** (3706): prompt assembly -> conversation store -> push/record -> retry machine -> runSteps ->
    compaction/reset -> reports. Last, because it calls everything.

## 9. Cross-module interfaces other clusters need from this one

- From **tools**: `Mode`, `mode`, `modeName`, `modeDesc`, `parseMode`, `setMode`, `setNetwork`, `net_by_user`,
  `Answer`, `ask` (callback slot), `ask_reason/ask_why/ask_tool/ask_text/ask_command`, `asking_once`,
  `commandPrefix`, `sessionPrefix`, `allowPrefix`, `endPrefixes`, `Status`, `By`, `verdict`, `Result`, `run`,
  `schema`, `subagent`, `Advisor`/`advisor`/`advisorCommand`/`advisorOn`/`advisor_hint`, `agyInfo`, `agyModel`,
  `userShell`, `ownGit`, `listFiles`, `have_fd`, `detect`, `undoLast`, `undoFrom`, `out_cap`, `notes`, `tell`,
  `own_at`, `said_to`, `files_read`, `files_changed`, `PathSet`, `changedHere`, `isGuarded`, `pathHint`,
  `todo_marker`, `arg_aliases`, `aliased`, `isTool`, `children`/`Child`, `agentRun`, `startAgents`,
  `stopAgents`, `stopBgAll`, `reapJobs`, `waitJobs`, `jobsRunning`, `agentsRunning`, `shellJobs`, `jobViews`/
  `JobView`, `stopJob`/`Stop`, `addEnd`/`endAt`/`End`, `killJobs`, `sweepGuarded`, `liveText`, `Preview`/
  `running`, `sub_ms`. (Users: tui, dash, main, agents, mcp, plan, summary, ui.)
- From **agent**: `cfg`, `effort`, `init`, `loadPrompt`, `promptReport`, `setModel`, `sessionStart`, `gitHead`,
  `projectRoot`, `projectAgentsFiles`, `project_agents_md`, `resume_`, `clear`, `user`, `wake`, `run`,
  `Outcome`, `steer`, `run_secs`, `lastText`, `lastExchange`, `userMessages`, `message`, `turnFrom`,
  `restartSessionAt`, `rewind`, `compactNow`, `systemBytes`, `pending_note`, `mode_note`, `wait_jobs`,
  `withhold`, `n_msgs`, `resumed`, `profile`, `ctx_tokens`, `ctx_limit`, `ctx_mode`/`CtxMode`, `elide_on`,
  `reset_at`, `max_steps`/`default_max_steps`, `max_retries`, `deadline_s/_at/_from/_wrap`, `timeLeftMs`,
  `stopWall`, `budget_tokens`, `granted`, `budgetUsed`, `subShare`, `countSub`, `meter_full`, `price`,
  `parsePrice`, `thinking`, `keep_reasoning`, `switch_drop`, `listed_vision`/`listedVision`, `tokens_in`,
  `tokens_out`, `token_use`/`Usage`, `fmtTokens`, `usageShort`, `usageReport`, `usagePanel`.
- From **session**, **undo**, **log**, **diff**, **agents**: listed in sections 1-5 (public API tables).
- File formats this cluster defines and others read: session JSONL (`start`, `prompt`, `request`, `tool`,
  `approval`, `mode`, `network`, `model`, `context`, `retry`, `repeat`, `text_call`, `end` records plus the
  message lines), the view file, tool-result wording, `/tmp/awl-<pid>-*` logs, the request body bytes.

## 10. The hardest 10 pieces

1. **tools.spawn and its relatives (startJob, adoptJob, holdOutput, drain, startSub)**: fork + child-side setup
   (setsid, dup2, prctl, close_range, sandbox exec) + a 5-fd poll loop with pidfd, signal fd and TUI ticks.
   Depends on whether Blood can run code between fork and exec safely (UNVERIFIED) and on raw-syscall access.
2. **Output shaping with redaction** (`shape`, head/tail ring with progress-frame collapse, `Preview`,
   `liveText`): byte-exact, tested exhaustively at every split offset against 7 credential shapes.
3. **The request text and its in-place edits** (agent `head`/`msgs`/`offs`; setCap's fixed-width field, unsay,
   dropOldReasoning, addMcpTools, setModel, elide, stripImages, compact rebuild): e2e compares request bytes.
4. **streamRetrying**: the retry/fix state machine (re-auth, template error, images, reasoning_effort, cap
   shrink, transient classes, Retry-After, deadline and budget limits, -p vs TUI reporting).
5. **runSteps**: about 17 ordered outcomes per reply, each with its own record, note and counter, plus Thens.
6. **undo's shadow git repository** (section 2): git plumbing through a private GIT_DIR, turn groups, shell
   before/after snapshots, AWL_CHANGES notes, restore through tools.write.
7. **session.zig durability and liveness** (section 4): single-write appends, flock liveness, view-file line
   accounting (`Rec.at/len`), restartCopy, sidecars; other processes (log, agents, subagents) read concurrently.
8. **edit/read wording** (`showLines` with interleaved key redaction and line-number rules, `editIn`,
   `missHint`, `showChanged`, CRLF and quote-escape rescue): about 25 tests of exact strings.
9. **Context reset/compaction** (`compact`, `Said`, `progress`, `defuse`, budget arithmetic with `promptEst`/
   `budgetRoom`/`cutResult`): integer formulas pinned by tests, text pinned by e2e.
10. **log.zig rendering** (section 3): TZif + POSIX TZ parsing, the hand-written JSON field scanning over large
    files, and its many output formats that tests/e2e.sh greps.

Nothing in this document was compiled or run in Blood; every statement about Blood is UNVERIFIED and comes from
reading /home/user/anomalyco/blood/skills/blood/SKILL.md and /home/user/anomalyco/blood/pkg/diff/README.md.
