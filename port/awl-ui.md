# awl-ui porting specification: `screen.zig`, `dash.zig`, `ui.zig`, `tui.zig`

Source of truth: `/home/user/awl/src/{screen,dash,ui,tui}.zig` (754 + 1882 + 3720 + 3357 = 9713 lines, read in full).
Line numbers below (`ui:1047`) refer to those files. Everything here was taken from reading the Zig source. About 130
user-visible message strings and the timing constants were re-checked against the source by grep after writing; the
prose descriptions of algorithms are summaries, so **when a summary and the cited source lines disagree, the source
wins** (keep `/home/user/awl/src` open while porting the pieces listed in section 7). In `{...}` templates the braces
are placeholders, and `[...]` marks an optional part; copy the literal format string from the source.
Blood facts are marked VERIFIED (I compiled and ran them with `blood test`) or UNVERIFIED. Only the two probes in
section 0 were run; no part of these four modules has been ported or compiled in Blood.

Counts (grep): screen 18 file-level `var`, 33 fns (12 pub), 13 tests; dash 53 vars, 71 fns (11 pub), 7 tests;
ui 141 vars, 186 fns (76 pub), 23 tests; tui 45 vars, 86 fns (3 pub: `restore`, `repl`, `bigBuffersLazy`, plus pub vars
`start_full`, `keylog_path`), 7 tests.

---------------------------------------------------------------------------------------------------

## 0. What Blood forces on this cluster (read first)

These four modules are the most global-state-heavy part of awl (257 file-level mutable variables, ~12 stored
function-pointer hooks, and a 4-way import cycle `ui <-> screen`, `ui <-> dash`, `tui -> all`, `ui -> tools -> ui`).

VERIFIED in Blood v0.0.19 (project at `/tmp/claude-0/s/888852506525/scratchpad/probes/awl-ui/p1`, `blood test` = 2 passed):

1. **No mutable top-level state.** `let x: u64 = 0`, `var x`, `static x` at file level are all rejected with exactly:
   `[load] rejected syntax_error: a top-level value is a `const`: `const NAME: u64 = 1``.
   So every `var` listed below must live in a state struct that is passed `mut` (or held behind a service/layer;
   layers refuse `mut` captures: `layer_captures_borrow`, per `docs/guide/effects.md`, UNVERIFIED by me).
2. **State struct + `mut` param + fixed array + payload enum + fn-pointer field all work.** This compiled and passed:

```blood
namespace p1

pub enum Esc { None, Esc, Csi, Osc }

pub struct Screen {
    pub text: std.bytes.Bytes
    pub starts: Vec<u32>
    pub esc: Esc
    pub scroll: u64
    pub color: [u8; 128]
    pub color_n: u64
    pub hook: fn(u64) -> u64
}

pub enum Key { None, Eof, Char(u8), Ctrl(u8), Up, Down }

fn twice(x: u64) -> u64 { x * 2 }

pub fn feed(mut s: Screen, data: [u8]) {
    for c in data {
        match s.esc {
            .None => {
                if c == 27 { s.esc = .Esc } else { s.text.push_byte(c) }
            }
            .Esc => { s.esc = if c == '[' { .Csi } else { .None } }
            _ => { if c >= 0x40 && c <= 0x7e { s.esc = .None } }
        }
    }
    s.color[0] = 7
    s.color_n += 1
}

pub fn name(k: Key) -> u64 {
    match k {
        .Char(c) => c.to_u64()
        .Ctrl(c) => c.to_u64() + 1000
        .None => 0
        _ => 1
    }
}

test "state struct, fn pointer field, payload enum" {
    let s = Screen { text: std.bytes.Bytes.new(), starts: [], esc: .None, scroll: 0, color: [0; 128], color_n: 0, hook: twice }
    feed(mut s, std.bytes.of_str("ab\x1b[31mcd"))
    assert s.text.len() == 4
    assert s.color[0] == 7
    let h = s.hook
    assert h(21) == 42
    assert name(.Char(65)) == 65
    assert name(.Ctrl(3)) == 1003
}
```

3. **Optional hooks work as `Option<fn() -> ()>` in a struct field**, set later, tested with `if h.redraw is .Some(f) { f() }`
   (VERIFIED). A plain `fn` pointer cannot capture state, and closures cannot be stored (language.md "Closures").
   Consequence: awl's hooks (`ui.redraw = &fullDraw`, `sys.tick = &pump`, `ui.scene = &owlEnd`, `ui.prompt_rows = &busyRows`,
   `ui.step_aside = &stepAside`, `tools.ask = &askUser`, `agent.steer = &takeQueued`, `sys.settle = &frame`,
   `sys.event = &selected`, `dash.Next`, `wrap.Wrap.out = &emit`) all read *module globals* in Zig. In Blood a stored
   `fn` pointer would need the whole app state as a parameter (`fn(mut App)`), which only works if there is ONE root
   state struct. **Recommended design: replace every hook with an enum tag in the root state + one central
   dispatcher** (e.g. `enum Settle { None, UiFrame }`, `enum Tick { None, Pump, UiTick }`, `enum Scene { None, OwlEnd }`)
   and call `dispatch_tick(mut app)`. This removes the cycles too. See section 6.
4. `(b.to_str() ?? "") == "..."` needs the parentheses (`??` binds looser than `==`; error was
   `type_mismatch: expected `str`, found `bool``). `"\x1b[12;1H"`, `"\u{2022}"`, `b.push_u64(n)`, `b.view_of()[i]`,
   `v[2..4].len()` all VERIFIED.
5. `blood map --sig 'std.sys.Tty*'` shows only `std.sys.Tty.prompt_no_echo` and `std.sys.TtyMode`; `pkg/terminal` has a
   full `Host` (raw mode, winsize, mouse, paste, input decoder) but every entry point `needs { HostSys, std.os.Libc,
   std.os.ExitCleanup }`. awl is "no libc" and does its own byte-level key parsing with very specific timing rules
   (burst detection, lone-Esc, 30 ms peek). **Do not use `pkg/terminal`/`pkg/tui` for the port**: their decoder and
   frame diffing would change the byte stream that `tests/tui.py` (6478 lines, PTY-driven) asserts on. The port needs
   from the sys cluster: raw `ioctl(TCGETS/TCSETS/TCSETSW/TIOCOUTQ/TIOCGWINSZ)`, `poll`, `read`, `write`, `statx`,
   `pread`, `inotify`, `waitid`, `kill`, `fork/execve/wait4`, `mmap` (UNVERIFIED whether Blood exposes these without Libc;
   that is the sys cluster's finding to make).
6. No `comptime` format strings: `Buf.print(fmt, args)` with `{d}`, `{s}`, `{d:.1}`, `{d:.2}`, `{d:.0}`, `{d:0>6}`,
   `{d:>2}`, `{s:<10}`, `{s:<11}`, `{s:<12}` must become string interpolation plus small helpers:
   `pad_left(s, n)`, `pad_right(s, n)`, `fixed(f64, decimals)`, `zero_pad(u64, width)`. Every site is listed per file.
7. Zig `[]const u8` slices into fixed buffers are returned everywhere ("good until the next call", `ui.muted()`,
   `outRow`, `stripMd`, `dur`, `ago`). In Blood return owned `str`/`Vec<u8>`; two places compare slice **pointers**
   as identity (`lk.color.ptr == ui.muted().ptr`, `s.ptr == ui.muted().ptr`, `says[..].ptr`, `t.ptr == s.ptr`): port
   these as an explicit enum/flag (details in dash section).
8. Text is **bytes, not validated UTF-8**, throughout (model output, file contents, terminal input can be invalid).
   Use `std.bytes.Bytes` / `[u8]` everywhere in this cluster, never `str` slicing (`s[a..b]` on `str` traps on a
   non-boundary: SKILL.md). Convert to `str` only for literals.

---------------------------------------------------------------------------------------------------

## 1. `screen.zig` (754 lines) — the full-screen transcript

### Purpose
Full-screen mode (`awl --full`, `/full`). ui's output byte stream (text, SGR colours, `\n`, `\r\x1b[K` rewrites) is
*fed* into a transcript of logical lines; `draw` paints the last N wrapped rows of it on the alternate screen with
caller-supplied bottom rows (live area, input, status). Supports scrolling that holds the top row steady while
output is added, prose wrapping at <=103 columns with hanging indents, mouse selection (press/drag) with
reverse-video highlight and plain-text extraction. Leaving the mode prints `all()` to the normal screen.
`cells()` is the single East-Asian/emoji width table used by the entire program.

### File-level state (all must move into a `Screen` state struct)
| name | type / init | role |
|---|---|---|
| `on` (pub) | bool false | full-screen mode active; read by ui/tui/dash |
| `text` | `Buf.init(1<<30)` | transcript: lines joined by `\n`, SGR kept verbatim |
| `starts` | `Buf.init(64<<20)` | little-endian u32 per line: byte offset of line start; **bit 31 = prose flag** |
| `esc` | enum {none, esc, csi, osc} | feed parser state |
| `seq`, `seq_n` | `[96]u8`, usize | CSI body being collected (params + final byte); `seq_n` may exceed 96 (overflow counted, not stored) |
| `cr` | bool | a bare `\r` seen: next printable/SGR/`K`/`J` clears the current line first |
| `scroll` (pub) | usize | rows the view is moved up from the bottom |
| `anchor`, `head` | `?Point`, `Point{l,a,b}` | selection start / current pointer cell (line index, byte range [a,b) in line) |
| `unseen` | usize | lines added while scrolled up |
| `hold`, `moved` | `?[2]usize` (line, byte), isize | when scrolled: text position at top of last frame, and rows scrolled since |
| `color`, `color_n` | `[128]u8`, usize | SGR sequences in force (concatenated `\x1b[...m`); prepended to each new line |
| `shown`, `shown_fill`, `shown_view` | `[512]Slot`, usize, usize | last frame's rows bottom-first (for mouse hit-testing) |

Constants: `prose_cols = 103` (pub), `prose_mark = "\x1b[=p"` (pub), `prose_bit = 1<<31`.
Types: `Point{l,a,b}`, `Row{a,b,sgr: []const u8}` (sgr is a slice *into the line*; port as offsets `sgr_a,sgr_b`),
`Slot{l, r: Row}`, `Hang{cols: usize = 0, bar: bool = false}`.

### Public API (Zig signature — contract)
- `pub var on: bool`, `pub var scroll: usize`.
- `pub fn lineCount() usize` — `starts.len / 4`.
- `pub const prose_cols = 103; pub const prose_mark = "\x1b[=p";`
- `pub fn feed(s: []const u8) void` — append terminal output to the transcript (state machine below).
- `pub fn cutTo(n: usize) void` — drop lines `>= n`; if `n>0` also drops the `\n` before and re-opens a fresh line via
  `newLine()` (so line `n` exists, empty, with current colours). Clears selection if it touched removed lines; `cr=false`.
- `pub fn reset() void` — forget everything (text, starts, scroll/hold, cr, esc, colour, anchor, shown_fill).
- `pub fn all() []const u8` — whole transcript bytes (prose marks are *not* in it; they were consumed by feed).
- `pub fn scrollBy(rows: isize) void` — if `hold != null`: `moved += rows` only. Else saturating add/sub on `scroll`;
  `scroll == 0` clears `unseen`.
- `pub fn toEnd() void` — `scroll=0; unseen=0; hold=null; moved=0`.
- `pub fn cells(c: []const u8) usize` — display width of ONE UTF-8 encoded code point: invalid -> 1; cp < 0x300 -> 1;
  in `joins` ranges -> 0; in `wide` ranges -> 2; else 1. **Tables must be copied verbatim** (screen:255-277): joins =
  0300-036F, 1AB0-1AFF, 200B-200F, 2060, 20D0-20FF, FE00-FE0E, FE20-FE2F, 1F3FB-1F3FF; wide = 87 ranges listed in the
  source. Note FE0F (VS16) is width 1 by table omission (test: `cells("⚠")+cells("\u{fe0f}") == 2`), and 200D (ZWJ) is 0.
- `pub fn draw(bottom: []const []const u8, cursor: ?[2]usize) void` — paint one frame (format below).
- `pub fn press(x, y: usize) void`, `pub fn drag(x, y: usize) void` — 1-based screen coords from SGR mouse reports.
- `pub fn selection(out: *Buf) void` — selected text, SGR stripped, lines joined by `\n`; nothing when no selection.

### Private helpers by job
- **Transcript**: `lineStart(i)` (u32 & 0x7fffffff), `line(i)` (`[start_i, start_{i+1}-1)` or to `text.len`),
  `newLine()` (adds `\n` if not first line, records start, appends `color[0..color_n]`, `unseen += 1` if scrolled),
  `markProse()` (sets bit 31 on the *last* start), `isProse(i)`, `clearLine()` (truncate to last line start, re-add
  colours; drops selection if it touches the last line), `setColor(m)`.
- **Width**: `lineCols(l)` (skip CSI via `escEnd`, sum `cells`), `escEnd(l, i)` (from `i+2`, skip until byte in
  0x40..0x7e, return `min(j+1, len)`).
- **Wrap**: `wrap(l, w, hang, out) []Row`, `rowsOf(i, w, out)`, `hangOf(l, w) Hang`, `indentOf(i, w)`, `before(slot) Hang`.
- **View**: `collect(view, w, rows) usize` (recursive once when scrolled past top), `rowsFrom(p, w)`.
- **Mouse**: `at(x, y, clamp) ?Point`, `range()`, `part(l, a, b)`, `drawRow(b, li, a, e)`.

### `feed` state machine (must be byte-exact)
`if lineCount()==0: newLine()`. Per byte `c`:
- state none: `27` -> esc, `seq_n=0`. `\n` -> `cr=false; newLine()`. `\r` -> `cr=true`. else: `if cr: clearLine()`;
  `cr=false`; `\t` -> append `8 - (lineCols(current line) % 8)` spaces (source: `"        "[cols % 8 ..]`); other -> append byte.
- state esc: `[` -> csi, `]` -> osc, anything else -> none (this is how the `\\` of `ESC \` ends an OSC).
- state csi: store byte if `seq_n < 96`; `seq_n += 1`; if `c < 0x40 or c > 0x7e` continue. Else state none and:
  - `m`: `if cr: clearLine(); cr=false`; append `"\x1b["` + `seq[0..min(seq_n,96)]`; if `seq_n <= 96` `setColor(seq[0..seq_n])`.
  - `p`: if `seq_n == 2 and seq[0] == '='` -> `markProse()` (the prose mark `\x1b[=p`; nothing appended).
  - `K`, `J`: `if cr { clearLine(); cr=false }`.
  - others (cursor moves): dropped.
- state osc: `7` (BEL) -> none; `27` -> esc; else stay.

`setColor(m)` (m = params + "m"): if `m[0]=='m' or m[0]=='0'` -> `color_n=0`; if `m[0]=='m'` or `m == "0m"` return;
if `color_n + 2 + m.len > 128` -> `color_n = 0`; append `"\x1b["` + m. (So `\x1b[0;1m` resets then stores itself.)

### `wrap(l, w, hang, out)` algorithm
State: `n` rows, `a` row start, `cols`, `sgr` (last SGR seen), `row_sgr` (SGR in force at row start), `sp/sp_cols/sp_sgr`
(position just after last space, columns there, SGR there). Loop: ESC at `l[i]` -> scan from `i+2` to final byte, `sgr =
l[i..j]`, continue (note: treats any ESC as CSI). Else `k = min(utf8 len or 1, remaining)`, `cw = cells`. If
`cols + cw > (a>0 ? w - hang : w) and cols > 0`: if `n == out.len` return; if `sp > a` break after last space
(`row = [a, sp)`, `a=sp`, `row_sgr = sp_sgr`, `cols -= sp_cols`) else hard break at `i` (`cols = 0`, `row_sgr = sgr`).
Then advance; if the char was a space record `sp`. Final row appended if room. Empty line -> 1 row. Row buffers:
`[1024]Row` on the stack in `collect`/`rowsFrom` (rows beyond 1024 are silently dropped); tests use `[8]`.
`w - hang` is unchecked subtraction (hang is always < w/2 by `hangOf`).

`rowsOf(i, w)`: prose -> `wrap(line, min(w, 103), hangOf(line, w).cols)`; other -> `wrap(line, w, indentOf(i, w))`.
`indentOf`: `w < 20 ? 0 : min(5, index of first non-space or 0)`.
`hangOf(l, w)`: scan skipping CSI; find first word (non-space run, at most 17 bytes past its start: breaks when
`i - word > 16`); `n` counts non-continuation bytes (code points, not cells); `indent` = columns before the word.
`m = wrap.marker(word)` (needs `wrap.zig`: enum `Mark{none,item,bar}`); `cols = m==none ? indent : n+1`;
return `cols*2 < min(w,103) ? {cols, bar: m==bar} : {cols: w<20 ? 0 : min(cols,5)}`.
Tests pin: `hangOf("• one...",80)={2}`, `"│ said"` -> `{2,bar}`, `"  10. ten"` -> `{6}`, plain -> `{0}`,
`"\x1b[0m   after a reset"` -> `{3}`, 50 spaces + word -> `{5}`.

### `collect` / hold logic
`room = min(view, rows.len)`. If `hold` set: `up = rowsFrom(hold, w) -| room + moved` (signed); `scroll = up` if `>0`
else `toEnd()`; clear hold/moved. Then walk lines from the last (skipping an empty last line) upward, rows bottom-first,
skipping `scroll` rows, filling up to `room`. If `fill < room and scroll > 0`: `top = got -| room`; if `top < scroll`
set `scroll = top` (clear `unseen` at 0) and recurse. Finally if `scroll > 0 and fill > 0`:
`hold = (rows[fill-1].l, rows[fill-1].r.a)`. `rowsFrom(p, w)`: number of rows from the row showing byte `p[1]` of
line `p[0]` to the end (same empty-last-line rule).

### `draw` output format (exact bytes)
```
\x1b[?2026h\x1b[?25l
for r in 0..view:   \x1b[{r+1};1H\x1b[0m  [hang spaces][ {quiet}│\x1b[0m␠ if bar ] {row.sgr} {row bytes, selection in \x1b[7m..\x1b[27m} \x1b[0m\x1b[K
if scroll>0 and view>0:  \x1b[1;{(w -| tw)+1}H\x1b[7m{t}\x1b[0m
     t = " ↓ {unseen} new · PgDn "  if unseen>0 else " ↑ {scroll} rows · PgDn "   (tw = code-point count)
for each bottom row k (last `foot` of them): \x1b[{view+k+1};1H\x1b[0m{row}\x1b[0m\x1b[K
if cursor: \x1b[{view+cr_row+1};{c[1]+1}H\x1b[?25h      (cr_row = c[0] -| (bottom.len - foot))
\x1b[?2026l
```
`h = termRows, w = termCols, foot = min(bottom.len, h -| 1), view = h - foot`. Hang: `before(slot)` is `{}` for a
line's first row (`r.a == 0`), else prose `hangOf(line, termCols)` or `{indentOf}`; with `bar`, `cols -| 2` spaces then
`{ui.sty(.quiet)}│\x1b[0m ` (so continuation rows of a quote keep the bar). One `write` of the whole frame
(`Buf.init(1<<20)` local). `drawRow` re-emits `\x1b[7m` after every escape sequence inside the selected part.

### Mouse / selection
`at(x,y,clamp)`: null if `shown_view==0` or (`y > shown_view` and not clamp); `from_top = shown_view - clamp(y,1,shown_view)`;
null if `>= shown_fill`; walk the slot's bytes with `col = 1 + before(slot).cols`; hit when `x < col + cw` (either half of
a wide char); past the end -> `{l, end, end}`. `press` sets anchor (and head); `drag` moves head (clamped) only if anchor.
`range()`: null if anchor==head position (click); ordered `[start(l,a), end(l,b)]`. `selection` strips CSI with `escEnd`.
Tests pin: press(2,3)+drag(2,4) over "ab[31m]cd / efgh" -> `"bcd\nef"`; backward past row end -> `"\nefg"`;
wide chars `"日本b"`; press below view selects nothing.

### Imports
`std`, `sys` (`termRows`, `termCols`, `writeAll`, `stdout`), `buf.Buf`, `wrap.zig` (`marker` only, lazily),
`ui.zig` (`sty(.quiet)` only, in `draw`). Reverse: `ui` uses `screen.{on, feed, cutTo, lineCount, cells, prose_mark}`;
`tui` uses `{on, scroll, scrollBy, toEnd, press, drag, selection, draw, all, reset, cells}`; `dash` uses `on`;
`fit.zig` and `wrap.zig` use `cells`. **Essential direction: ui -> screen.** Break the back-edge by passing the quiet SGR
string into `draw` (or moving `cells` to a leaf module `width` that `screen`, `fit`, `wrap`, `ui` all import).

### OS / protocol
`write(1, frame)`; terminal size via `sys.termRows/termCols` (ioctl TIOCGWINSZ in sys). Escape sequences emitted:
DEC 2026 synchronized output, `?25l/h`, CUP, SGR 0/7/27, EL. Consumed: CSI `m`, `=p` (private prose mark), `K`, `J`, OSC
(BEL or ST terminated). No files, env vars or external programs.

### Zig techniques needing thought
- `Buf` (mmap-reserved 1 GiB / 64 MiB virtual, never reallocates): use `std.bytes.Bytes` + `Vec<u32>` (drop the
  hand-packed LE u32 array: `starts: Vec<u32>` with bit 31 flag kept, or a parallel `Vec<bool>`).
- `std.mem.readInt/writeInt(u32, .little)`, `std.mem.indexOfNone`, `std.unicode.utf8ByteSequenceLength` (returns error
  for 0x80..0xBF and 0xF8+ lead bytes -> `catch 1`), `std.unicode.utf8Decode` (rejects overlongs, surrogates, >10FFFF ->
  `cells` returns 1), `utf8CountCodepoints`, `std.fmt.bufPrint`, saturating ops `-|`, `-|=`, `@intFromBool`.
  Write one shared `utf8_len(lead: u8) -> u64` (1 for invalid) and `utf8_decode([u8]) -> Option<u32>` with Zig's exact
  validity rules; Blood's `std.text.decode_char` is for `str` (valid UTF-8) and is UNVERIFIED on raw bytes.
- Slices of slices as rows (`Row.sgr`), `[512]Slot`/`[1024]Row` stack arrays: use `Vec<Row>` reused across frames.
- Recursion in `collect` (at most once more).

### Tests (13)
cells widths (emoji 2, combining 0, VS16 pair = 2); colour carried across lines and on rewritten line; transcript
lines/colours/`\r\x1b[K`/cursor moves dropped; wrap escapes take no room + colour carry; scroll past top clamps;
unseen/OSC-ST; selection forward/backward/multi-line; wide-char selection + press below view; wrap at spaces;
prose width cap (100 at w=200) and mark not in `all()`; hanging indent + tab stop; hold-top-row across wraps/growth/
resize/taller foot; 30 000-char line end visible. All are pure (no terminal) and port directly — do these first.

### Byte-exact behaviours / test-suite strings
`tests/` greps `new · PgDn` and `rows · PgDn` (the scroll chip). `tests/screen.sh` + tui.py full-screen cases read the
frame as a terminal would, so row positions, `\x1b[K` placement and the hang/bar rendering matter.

### Size / risk
~450 lines of Blood + 200 of tests. **Low-medium risk**: pure byte logic, no OS beyond one write. Risk points: `hold`
arithmetic (signed/saturating), `wrap` break rule, width table transcription.

---------------------------------------------------------------------------------------------------

## 2. `dash.zig` (1882 lines) — the "agents & sessions" view and the kid rows

### Purpose
The `←` view: a full-screen, live list of sessions (this folder or all), background agents, subagents (nested under
their parent) and this awl's background shell jobs, with a preview pane (state, pending question, end of the
conversation or the job's log tail). Keys: open a session, start/message/stop a background agent, answer its question,
rename/fork/delete a session, stop a job, search. It runs either with its own key loop (`run`/`loop`) or driven tick by
tick while a turn runs (`open`/`feed`/`tick`/`close`). Separately it owns the **kid rows**: per-subagent / background-
agent status rows shown above the timer line during a turn (`pollKids`, `kidRows`, `clearKids`).

### File-level state
List/view: `on` (pub), `rows_mem: Buf(max_rows*@sizeOf(Row))`, `rows: []Row` (view into rows_mem, 400 max),
`lines: [444]Line`, `n_lines`, `sel`, `sel_name_b[72]/sel_name_n` (selected session file name, survives rescans),
`top`, `all_folders`, `filter_b[128]/filter_n`, `mode: Mode{list,search,new_agent,message,rename,confirm_delete,confirm_stop}`,
`line_b[8192]/line_n` (input line), `pasting`, `flash_b[300]/flash_n/flash_bad`, `zoom`, `scroll`,
`q_mem: Buf(64<<20)` (selected agent's whole question), `q_drawn: u64` (Wyhash of the question on screen, 0 none),
`q_opened: u64` (ns), `q_over`, `q_top`, `frame`/`last_frame: Buf(1<<20)`, `pending_b[48]/pending_n/pending_until`
(prompt prefix of a just-started agent to auto-select), `open_b[600]` (returned path storage), `this_name` (basename of
`session.path`), `busy` (pub: this session's turn is running behind the view), `last_scan`, `last_live` (ns),
`ino: fd_t = -1` (inotify fd), `watch_live`, `watch_list`.
Jobs: `jobs_b: [40]JobView`, `jobs: []JobView`, `sel_job` (job id, 0 = a session is selected), `stop_id`,
`tail: Buf(80<<10)`, `tail_key: [4]u64` (job id, log size, mtime sec, ended?), consts `tail_read = 64<<10`, `lost = 16<<10`.
Kids: `kids: [32]Kid`, `kids_n`.
Preview: `pv: Buf(8<<20)` (entries: style byte `u`/`a`/`t`, text, NUL), `pv_name_b[72]/pv_name_n`, `pv_size`,
`last_tool_at`, `last_tool_n`. Function-local statics: `wrap.S.line: Buf(1<<20)`, `stripMd.S.b: [8192]u8`.
Constants: `max_rows = 400`, `spinner = ["⠋","⠙","⠹","⠸","⠼","⠴","⠦","⠧","⠇","⠏"]`, `child_mark = "agent: "`.

### Public API
- `pub const Key = union(enum) { none, eof, char: u8, ctrl: u8, up, down, left, right, enter, esc, back, del, tab, pgup, pgdn, home, end, paste_start, paste_end };`
- `pub const Action = union(enum) { close, open: []const u8 };` (`open` path points into `open_b`; return an owned str)
- `pub const Next = *const fn (ms: i32) Key;` — reads next key or `.none` after `ms`.
- `pub var on: bool`, `pub var busy: bool`.
- `pub fn waitFd() sys.fd_t` — inotify fd (or -1) for the caller's poll set.
- `pub fn waitMs() i32` — 100 if spinning; 300 while a pending agent is awaited; with inotify 4000 (all folders) / 2000; else 400.
- `pub fn run(next: Next) Action` — `open(); defer close(); return loop(next)`.
- `pub fn loop(next: Next) Action` — `loop { draw(); if feed(next(waitMs())) |a| return a; refresh(); }` (does not close).
- `pub fn open() void` — take the screen (below).
- `pub fn close() void` — `on=false; stopWatch(); out("\x1b[0m\x1b[H\x1b[2J\x1b[?25h"); if !screen.on out("\x1b[?1049l");` free buffers.
- `pub fn feed(k: Key) ?Action` — `.none` -> null, `.eof` -> `.close`, else `key(k)`.
- `pub fn tick() void` — `refresh(); draw();`
- `pub fn pollKids(bg: bool) void` — re-read status files of this awl's subagents (and bg agents when `bg`); sets `ui.subs`, `ui.bgs`.
- `pub fn clearKids() void` — `kids_n = 0; ui.subs = 0; ui.bgs = 0`.
- `pub fn kidRows(b: *Buf, w: usize, max: usize, nl: []const u8) usize` — append up to `max` rows (each ended by `nl`), return count.

`open()` exactly: `on=true; this_name=basename(session.path); ui.sceneEnd(); if !screen.on out("\x1b[?1049h");
out("\x1b[?25l\x1b[H\x1b[2J"); mode=.list; zoom=false; scroll=0; flash_n=0; pv_name_n=0; last_frame.reset();
sel_name = this_name; sel_job=0; tail_key=0; rescan(); if n_lines>1 and lines[0].header==1 { sel=1; remember() };
last_scan=last_live=now; startWatch()`.

### Private helpers by job
- **Watch (inotify)**: `startWatch()` (dir = `session.dirPath`; mask `IN_CREATE|DELETE|MOVED_FROM|MOVED_TO|CLOSE_WRITE|MODIFY|
  DELETE_SELF|MOVE_SELF|ONLYDIR|DONT_FOLLOW`; `ino = agents.watchDir(d, mask)`), `stopWatch()`, `drainWatch()` (read loop on
  the non-blocking fd into a 4096-byte aligned buffer; parse `struct inotify_event {wd:i32, mask:u32, cookie:u32, len:u32,
  name[len]}`; `Q_OVERFLOW/DELETE_SELF/MOVE_SELF/IGNORED` -> both flags, and rewatch for the last three; name ending
  `.live` -> `watch_live` (+ `watch_list` if created/deleted/moved or `listedWithoutLive`); created or name ending
  `.jsonl`/`.title` -> `watch_list`; `rc==0` -> rewatch + both; EINTR retry; other errno (EAGAIN) stop), `listedWithoutLive(name)`.
- **Refresh**: `refresh()` (drain; `jobs = tools.jobViews`; rebuild if count changed; live re-read when `watch_live or
  watch_list or now - last_live > (ino>=0 ? 2000 : 250) ms` -> `r.refreshLive()` for rows with `has_live`, rebuild; list
  rescan when `watch_list or now - last_scan > (pending ? 300 : all_folders ? 4000 : 2000) ms`), `rescan()`
  (`agents.scan(all_folders ? null : session.start_cwd, rows)`; pending-agent auto-select by `startsWith(r.title(), pending)`),
  `rebuild()`.
- **Grouping/order** (`rebuild`): rows not `underParent` and matching the filter; sort key: `group` (0 needs you: live,
  alive, not this, kind bg, waiting; 1 running: running or waiting; 2 rest), then "this session" first, then `mtime`
  descending, then index. Emit header line `{header: g+1}` when the group changes (before group 2, first `jobLines()`:
  header 4 + one line per matching job), each row, then its children (rows whose `parent()` == row name, oldest first =
  reverse scan order) with `child: true`. If group 2 never appeared, `jobLines()` at the end. Re-find selection by job id
  or session name; else first non-header line. Uses `std.sort.pdq` over `[max_rows]u16` with a comparator reading globals.
- **Selection**: `selected() ?*Row`, `selectedJob() ?*const JobView`, `remember()`, `move(d: isize)` (skips headers, resets
  `scroll`, `q_top`), `isThis`, `group`, `underParent`, `watchable` (`has_live and alive and kind != .tui`), `matches`
  (case-insensitive substring in title or cwd), `spinning`, `spinFrame` (`spinner[(nowNs/100ms) % 10]`).
- **Keys**: `key(k)`, `inputKey(k)`, `startInput(mode, text)`, `addInput(c)`, `submit()`, `jobKey(k, j) bool`, `stopSelected()`.
- **Actions**: `fork(src, title) ?[]const u8` (read whole file up to 256 MiB, `session.newFile`, write, `.title` sidecar
  `"{title cut to 150 cols} (fork)"`), `flash(bad, fmt, args)`.
- **Drawing**: `draw()`, `listLine(o, li, w, title_col)`, `hints(o, w)`, `preview(r, x, y, w, h)`, `previewJob(j, ...)`,
  `paint(head, body, x, y, w, h)`, `pvRow(b, x, y, w, l)`, `Out{b, col, quiet}` with `sgr/text/pad`.
- **Looks**: `Look{icon, color, word, detail}`, `look(r, buf)`, `ended(r, buf)`, `jobLook(j, buf)`, `ago(secs, buf)`,
  `dur(secs, buf)`, `shownTitle(r)`, `tailPath(p, w, ob)`, `homeShort(dir, ob)`, `cutCols(s, w)`, `bold()`.
- **Preview data**: `loadPreview(r)`, `toolEntry(text)`, `entry(style, text)`, `wrap(rows_out, style, text, w, first_prefix,
  prefix)`, `stripMd(l)`, `cutLines(s, n)`, `loadTail(j)`, `logStat(j)`.
- **Kids**: `Kid{path_b[512], path_n, title_b[160], title_n, here, seen, up, info: agents.Info, final: agents.Final}` with
  `path()`, `state()`, `runs()`; `kidAt(path) ?*Kid`, `bgKid(jsonl, info)` (callback for `agents.poll`), `ran(pid) bool`,
  `kidRow(o, k, w, title_w)`.

### Key map (list mode) — `key(k)`
`paste_start/paste_end` toggle `pasting`; while pasting, keys are ignored in list/confirm modes. Non-list modes ->
`inputKey`. If a job is selected, `jobKey` first.
| key | action |
|---|---|
| up / `k`, down / `j` | `move(-1)`, `move(1)` |
| pgup / pgdn | zoom+q_over: `q_top -|= 10` / `+= 10`; zoom: `scroll += 10` / `-|= 10`; else `move(-10/10)` |
| home / end | `move(-400)` / `move(400)` |
| left | not zoomed -> `.close`; else unzoom |
| esc | unzoom, else clear filter (+rebuild), else `.close` |
| ctrl 3 (Ctrl-C), `q` | `.close` |
| tab | toggle `all_folders`, rescan |
| enter / right | this session -> `.close`; child -> toggle zoom; live+alive: bg -> toggle zoom, else flash `open in another terminal (pid {d})`; `busy` -> flash `this session is still working: open another when its turn ends`; else `.open(path)` |
| back / del | this or live -> flash `in use: stop it first`; else `confirm_delete` |
| space | toggle zoom (scroll=0) |
| `/` | search input seeded with the filter |
| `n` | new_agent input |
| `m` | this -> flash `this is the session at your prompt: type there`; child -> `a subagent is continued by its parent only`; live tui -> `open in another terminal (pid {d}): type there`; else message input |
| `r` | rename input seeded with title |
| `f` | child -> flash (same text as m); busy -> `this session is still working: fork when its turn ends`; `fork` fails -> `could not fork`; else `.open(new path)` |
| `x` | watchable and pid>0 -> `kill(pid, SIGINT)`, flash `stopping “{title cut 40}”…`; else `not running` |
| `y` `d` `a` | if live+alive+waiting: for y/a, **refuse unless the exact question is on screen**: if `now - q_opened < 500ms or q_drawn == 0 or q_drawn != Wyhash(seed 1, agents.readQuestion(...))` -> `zoom=true; q_opened=now; q_top=0; flash "read the question first: y then allows it"`. Else write sidecar `.answer` with `"y"`/`"a"`/`"n"`, flash `allowed`/`denied`. Not waiting and `d` -> `nothing to deny (⌫ deletes)` |

Job selected (`jobKey`): enter/right/space toggle zoom; back/del -> `a job goes from the list when awl ends`; `x` ->
running: `confirm_stop` else `it has ended`; `m r f y d a` -> `a shell job: x stops it`; others fall through.
`stopSelected`: `tools.stopJob(id)` -> `.stopped`: `job {d} stopped · the model is told with its next tool result or your next prompt`;
`.ended`: `job {d} had already ended`; `.left`: `job {d}: not all of it has ended yet; it may have started something in a process group of its own`.

Input modes (`inputKey`): esc/left cancel (search also clears the filter); Ctrl-C cancel; Ctrl-U clear; back deletes one
UTF-8 char; enter: while pasting adds `\n`, in confirm modes cancels, else `submit()`; char: confirm modes -> `y`/`Y` submit,
anything else cancel; else append; tab -> space. In search mode every key copies the line into the filter and rebuilds.
`submit()` (text trimmed of space/newline/tab):
- new_agent: `agents.spawn(text, null, agent.cfg.model, @tagName(tools.mode))` -> flash
  `◆ started a background agent · it shows up here in a moment`; pending = first <=48 bytes cut back to a char
  boundary (`& 0x80` test), `\n`/`\t` -> space; `pending_until = now + 6s`. Failure: `could not start an agent`.
- message: live bg -> `agents.sendInbox` -> `sent · it reads it before its next step` / `could not send`; else
  `agents.spawn(text, path, ...)` -> `◆ continuing “{title 40}” in the background` / `could not start an agent`.
- rename: `agents.putSidecar(path, ".title", text)`; rescan.
- confirm_delete: `agents.remove(path)`; `move(1)`; rescan; flash `deleted “{title 40}”`.
- confirm_stop: `stopSelected()`.

### `draw()` layout (exact)
Return without drawing when `w < 20 or h < 8`. Frame built in `frame`, wrapped in `\x1b[?2026h` ... `\x1b[?2026l`, and
**written only if different from `last_frame`** (byte compare).
- Row 1: `\x1b[1;1H`, accent+bold ` ◆ awl` (6 cols), plain+fg `  agents & sessions` (19), then yellow
  `   ? {n} need{s} you` (s when n==1; max 30 cols) if any waiting, accent `   ◆ {n} running` (max 20) if any running
  (counts over `watchable` rows), pad to `w - right_w`, muted scope (`all folders` or `tailPath(homeShort(start_cwd),
  max(w -| (col+4), 12))`; `right_w = min(cols(scope)+2, w -| (col+2))`, text width `right_w -| 1`), plain, `\x1b[K`.
- Row 2: `\x1b[2;1H{muted}` + `─` x w + `{plain}\x1b[K`.
- Geometry: `body_top = 3; body_h = h -| 4; wide = w >= 110 and !zoom; list_w = zoom ? 0 : wide ? clamp(w*45/100, 48, 76) : w;
  list_h = zoom ? 0 : wide ? body_h : max(min(body_h*45/100, n_lines+1), min(body_h, 5))`; preview at
  `pv_x = zoom ? 1 : wide ? list_w+3 : 1`, `pv_y = (zoom or wide) ? 3 : 3+list_h+1`, `pv_w = zoom ? w-|2 : wide ? w-|(list_w+4) : w-|2`,
  `pv_h = (zoom or wide) ? body_h : body_h -| (list_h+1)`.
- Scrolling `top`: keep `sel` visible; keep a section title with its first row (the one-liner at dash:811).
- `title_col` = max over visible non-header lines of `2 + cols(title)` (+7 for `agent: ` on children; job: `cols(cmd)`),
  capped at `(list_w -| 11) * 6 / 10`.
- Each body row `i`: `\x1b[{3+i};1H`, list line if `i < list_h`; empty list message on `i == 1`:
  `   no session matches` (filter) or `   no sessions here yet · n starts a background agent`; in wide mode pad to
  `list_w+1` and muted `│`; then `\x1b[0m\x1b[K`.
- Narrow, not zoomed: rule row of `─` at `pv_y - 1`.
- Then `previewJob`/`preview` paint into the frame with absolute CUPs.
- Row `h-1`: input line (label in accent: ` search › `, ` new background agent › `, ` message › `, ` rename › `,
  ` delete this session? y/n `, ` stop background job {d} and the processes in its group? y/n `; text in fg showing the
  *end* of a long line; cursor at `(h-1, col+1)`) or the flash (yellow if bad else green: space + text cut to `w -| 2`).
- Row `h`: `hints`. Then `\x1b[{r};{c}H\x1b[?25h` or `\x1b[?25l`.

`listLine` headers: `   NEEDS YOU` (1), `   RUNNING` (2), `   BACKGROUND JOBS` (4), `   SESSIONS` /
`   SESSIONS · ALL FOLDERS` (3), muted. Row: accent ` ▌` if selected else 2 spaces; child: muted `   └`; look colour:
space, icon, space; age right-aligned (`dur(live.elapsed())` if watchable else `ago(wallSec - mtime)`), `right = cols(age)+2`;
`avail = w -| (col + right)`; if `avail > 56`: `title_w = min(title_col, avail)`, detail gets the rest; else if
`avail >= 32` and the look is not muted and not this session: one-word detail (`quiet ...` without the leading ` · `, or
`step {d}` when running, or `lk.word`); fg (+bold if selected) title (children prefixed `agent: `), muted (or yellow when
the look is yellow) detail, optional ` · quiet {dur}` (yellow when `quiet() >= 60`), then age in muted. In all-folders mode
detail is `{basename(cwd)} · {detail}`.

`look(r)`: this+busy -> spinner/accent/`running`/`this session · {doing}` (or `this session · working` without live);
this -> `●`/accent/`this session`/`at your prompt`; no live or final != idle -> `ended`; alive tui -> spinner or `◉`,
accent, `open in another terminal`, doing or `idle`; else by `agents.shownState`: waiting `?`/yellow/`needs you`/
`wants to {question}`; running spinner/accent/`running`/`step {d} · {doing}`; done/failed/stopped/timed_out -> `ended`;
idle `○`/muted/`saved`.
`ended(r)`: done `✓` green `done in {dur}{ · N file(s) changed}`; failed `✗` red `failed: {why}` or `ended unexpectedly`;
timed_out `✗` red `timed out after {dur}{: why}`; stopped `■` yellow `stopped after {dur}{ · m continues it}` (suffix only
when `parent_n == 0`); else `○` muted `saved`.
`dur`: `<60` `{d}s`; `<3600` `{d}m {d}s`; else `{d}h {d}m`. `ago`: `<60` `now`; `{d}m`; `{d}h`; `{d}d`.
`jobLook`: running: spinner/accent `running {dur}{ · no output for {dur}}` (when log mtime known and idle >=
`agents.quiet_min` = 10 s); stopped: `■` yellow `you stopped it after {dur}`; held: `✓` muted `ended after {dur}`; else
`✓` green / `✗` red, word `exit {code}`, detail `exit {code} after {dur}` (word and detail share one buffer: `buf[80..]`
and `buf[0..80]`).

`hints`: non-list modes: ` y deletes · any other key keeps it` / ` y stops it · any other key lets it run` /
` ⏎ done · esc cancel · ctrl-u clears`. Job selected: ` PgUp/PgDn scroll` or ` space expand` (24 cols), ` · x stop` if
running, then ` · space or esc back` / ` · n new agent · / search · esc back`. Zoom:
` PgUp/PgDn scroll · m message · x stop · y/d answer · space or esc back`. Else the key/label table in order
`y allow, d deny, ⏎ open, n new agent, m message, x stop, r rename, f fork, ⌫ delete, / search, ⇥ this folder|all folders,
space expand, esc back`, skipping y/d unless waiting, x unless running, ⏎ when running; stop when the next does not fit
(`need = cols(key)+cols(label)+3`); keys fg+bold, labels muted, two spaces between.

### Preview pane
Rows are built as text lines `style byte + text + \n` in two buffers (head `rb`, body `cv`) then `paint`ed: styles
`T` title (fg bold), `S` state / `t` tool (muted), `Q`/`q` question (yellow), `u` user (bold; first row `› ` accent then
bold text — note `t[4..]` skips the 3-byte `›` and the space), `a` assistant (fg), `_` spacer (blank row, not drawn).
`paint`: head rows top-down, then the **end** of the body that fits (`first = total -| room -| scroll`), `scroll`
clamped to `total -| room`; when scrolled a mark `↓ {scroll} more` in muted at `(y+h-1, x + w -| 10)`.
`pvRow` positions with `\x1b[{y};{x+1}H`.
- Session head: title (`wrap 'T'`), meta `"{icon} {word} · {model or ?} · {tailPath(homeShort(cwd), 36)} · {elapsed or ago}"`
  (`'S'`, continuation prefix two spaces).
- Waiting: full question via `agents.readQuestion` rendered by `ui.askRows(&qb, q, w)`; `head = rows so far + 2`;
  `fits = head + n + 2 <= h`; adds `_`, `Q? wants to`; `q_over = zoom and !fits` (then head is dropped entirely);
  `room = min(n, fits ? n : (zoom ? h : h -| head) -| 1)`; `q_top` clamped; footer: fits -> `q  y allow · d deny`; zoom ->
  `q  rows {a}–{b} of {n} · PgUp/PgDn`; else `q  … {d} more rows: space shows them`. `q_drawn = Wyhash(1, q)` only if
  `q.len > 0 and (fits or zoom)`.
- Else if detail non-empty, not this, look not muted: detail (`S`, prefix two spaces) and, if quiet,
  `q  nothing new for {dur}`.
- Dead bg agent whose word != `done`: `log: {homeShort(sidecar(path, ".log"))}`.
- `_`, then the conversation's end from `pv`: `u` entries (first 8 lines, prefix `› ` / two spaces, blank row before
  each user entry after the first), `a` entries (markdown stripped), tool entries one row `t  ▸ {fit.row(text, w -| 4)}`;
  empty -> `(nothing yet)`.
- Job preview: cmd (`T`; when `cmd.len >= 296` replace the last `\n` by `…\n`), `"{icon} {detail} · background job {id}{
  · left running by a command that ended}"`, `log: {path}`, `_`, then the log tail: zoomed -> whole lines hard-wrapped at
  `fit.prefix(r, w)`; else one row per line via `fit.add`. Empty tail: `(output that may be part of a key is not shown)`
  if the log has bytes, `(no output yet)` if running, `(no output)`.

`loadPreview(r)`: statx size; skip when same name and size as last time. Read the last 512 KiB with `pread`; if
`redact.on` cut to `redact.scan(buf).len` (**in-place redaction that may shrink the buffer**); when not from offset 0
drop the first partial line; for each JSONL line (`len >= 10`, not starting `{"awl"`): `role = agents.field(line,"role")`;
user: `content` or (image parts) `text`; assistant: non-blank `content` as `a`, then every tool call found by plain
substring search: `"tool_calls":[` then repeated `"name":"` -> `agents.unquote` (40 bytes), `"arguments":"` -> unquote
(4096) and from that JSON take the first non-empty of `command`, `path`, `pattern`, then `tools.arg_aliases[0..7]`; cut
to 300 bytes; replace every occurrence of `r.cwd()` with `.` (`std.mem.replace`), strip leading `./`; entry
`"{name} {arg}"`. `toolEntry` folds an identical consecutive tool line into `"{text}  ×{n}"`.
`wrap(rows_out, style, text, w, first_prefix, prefix)`: returns if `w < 8`; per `\n` line: trim trailing space/`\r`; for
style `a`: toggle `code` on lines starting (after spaces) with ```` ``` ````, and `stripMd` lines outside code (and the
fence line itself: so ```` ```c ```` shows as `c`); expand tabs/sanitize via `fit.addRow(&line, l, maxInt)`; blank lines
emit a bare style row (not for the very first line); else repeatedly take `cutCols(l, w - cols(prefix))`, backing up to
the last space if `sp > take.len/3` and something non-space precedes it; rest is left-trimmed.
`stripMd`: drop leading `#`s only if followed by a space (so `#206` stays), remove every `` ` `` and every `**` pair.
Tests pin: `"## Fix **it**\n```c\n#include <a.h>\n    x = `y` ** 2;\n\tz\n```\n- a\n  - b\n#206"` at w=40 ->
`"aFix it\nac\na#include <a.h>\na    x = `y` ** 2;\na        z\na\na- a\na  - b\na#206\n"`.

### Kid rows (shown by ui above the timer line)
`pollKids(bg)`: mark all unseen; for each `tools.children(&[24]Child)`: `kidAt(path)` (new kid: read title via
`agents.titleOf`, and `here` = first JSONL line's `cwd` field == `session.start_cwd`), `had = agents.readLive(path,&info)`,
`up = had and info.pid == child.pid`, `final = (up and alive) or (!up and !ran(pid)) ? {} : agents.finalOf(path, true)`.
With `bg`: `agents.poll(null, &bgKid)` (skips agents that ended before `agents.runStart()`). Compact unseen kids away.
`ui.subs`/`ui.bgs` = running kids started here, by `info.kind`.
`ran(pid)`: `waitid(P_PID, pid, &si, WEXITED|WNOHANG|WNOWAIT)` succeeded and `si.si_pid == pid` (peek, do not reap).
`kidRows(b, w, max, nl)`: total = kids with `here`; return 0 if `total == 0 or max < min(total, 2) or w < 24`;
`title_w = min(max title cols, (w-4)*45/100)`; `show = total > max ? max-1 : total`; running kids first then ended; each
row then `ui.plain()` + `nl`; overflow row `"{quiet}   … {d} more · ←{plain}{nl}"`.
`kidRow`: ` ` + icon (`?` you / `✓` ok / `✗` bad / `■` you / `◆` live; a kid that runs but is not `up` is shown as
running) + ` `, title (or `…`) in `.text` padded to `3 + title_w + 2`, then in `.quiet`: ended -> `ended(row).detail`
(a synthetic `Row{parent_n: kind != bg, final}`); not up -> `starting`; else
`"step {d} · {doing}"` or `"needs you · ← · wants to {question}"` cut to leave room for ` · {elapsed}` and
` · quiet {dur}` (quiet in `.you` when `>= 60`).
Exact expected output (test, colour off, w=80):
```
 ◆ read the scheduler  step 3 · bash make test · 41s
 ◆ list the tests      step 3 · bash make test · 1m 56s · quiet 1m 15s
 ◆ one more            step 3 · bash make test · 41s
 ✗ check the docs      failed: boom
```
and at w=55 ` ◆ list the tests      step 3 … · 1m 56s · quiet 1m 15s`; overflow `\n   … 3 more · ←\n`.

### Imports and symbols used
- `sys`: `writeAll, stdout, nowNs, wallSec, close, fd_t, open, read, check, z, getenv, termCols, termRows, readFile, envp` (tests).
- `ui`: `sceneEnd, color, plain, muted, accent, fg, yellow, green, red, sty, askRows, subs, bgs` (writes `subs`/`bgs`).
- `agents`: `Row` (+ `name/title/cwd/model/parent/path/refreshLive`, fields), `Info` (+ `doing/question/elapsed/quiet`),
  `Final` (`state, ms, why_n, why()`), `State`, `scan, poll, watchDir, shownState, readQuestion, putSidecar, sidecar,
  remove, spawn, sendInbox, readLive, finalOf, runStart, titleOf, field, unquote, quiet_min`.
- `session`: `path, start_cwd, dirPath, newFile` (+ tests: `setMeta, create, append, close, list, Entry, start_meta`).
- `tools`: `JobView, jobViews, liveText, stopJob, mode, arg_aliases, Child, children`.
- `agent` (lazy): `cfg.model`. `screen`: `on`. `fit`: `cols, row, prefix, add, addRow`. `redact`: `on, scan`. `buf.Buf`.
- Cycle: `ui.stage` calls `dash.kidRows` (lazy import) and dash calls many `ui.*`. **Essential direction: dash -> ui**
  (colours, askRows). Break the back-edge by moving the kid rows (`Kid`, `pollKids`, `kidRows`, `clearKids`, `ended`, `dur`)
  into their own module `kids` that both import, with `subs/bgs` returned instead of written into ui.

### OS / files / protocols
- syscalls: `inotify` read (via `agents.watchDir` fd), `kill(pid, SIGINT)`, `statx(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW,
  SIZE|MTIME)`, `statx(fd, "", AT_EMPTY_PATH, SIZE|TYPE)` + `S_IFREG` check, `open(O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)` for
  job logs (a link or FIFO planted in the log's place is never read), `pread`, `read`, `write`, `waitid`, `close`.
- files: session directory (`session.dirPath`, i.e. `$XDG_STATE_HOME/awl/sessions`), `<session>.jsonl`, sidecars
  `.live` (status JSON), `.title`, `.answer`, `.log`, question file (via agents); job logs (`JobView.log`).
- env: `HOME` only. External programs: none directly (`agents.spawn` re-execs awl).
- terminal: `?1049h/l` (only when not already full-screen), `?25l/h`, `\x1b[H\x1b[2J`, `?2026h/l`, CUP, `\x1b[K`, SGR.
- hashing: `std.hash.Wyhash.hash(1, bytes)` only as an in-process fingerprint -> any 64-bit hash works (not persisted).

### Zig techniques needing thought
- `Row` array carved out of a `Buf` by pointer cast (`@ptrCast(@alignCast(rows_mem.items().ptr))[0..400]`): use `Vec<Row>`.
- `union(enum)` with payload capture `|c|` -> Blood payload enums (VERIFIED).
- Comparator struct reading globals for `std.sort.pdq`: `Vec.sort_by` with a closure literal (SKILL.md signature
  `.sort_by((T,T)->Ordering)`; stability irrelevant because the key ends with the index).
- Pointer-identity colour tests: `lk.color.ptr != ui.muted().ptr` and `Out.sgr`'s `o.quiet = s.ptr == ui.muted().ptr`
  (when leaving a muted run it first emits `ui.plain()`). Port `Look.color` as an enum `Tone { Accent, Muted, Yellow,
  Red, Green, Fg }` and give `Out.sgr` the tone. Note `ui.muted()` returns `""` when colour is off, and then pointer
  identity still distinguishes it in Zig; the enum keeps that.
- `for ... else` loops with labelled breaks (`kidAt`, arg lookup), `inline` struct statics, `comptime f` flash format.
- `std` pieces: `fmt.bufPrint`; `mem.{eql, startsWith, endsWith, indexOf, indexOfScalar, lastIndexOfScalar, trim,
  trimStart, trimEnd, splitScalar, count, replace, copyForwards, zeroes}`; `ascii.indexOfIgnoreCase`; `fs.path.{basename,
  stem}`; `unicode.utf8ByteSequenceLength`; `math.{lossyCast, maxInt}`; `sort.pdq`; `hash.Wyhash`; `time.ns_per_ms/_s`;
  `os.linux.{IN.*, inotify_event, Statx, statx, pread, kill, waitid, siginfo_t, W.*, S.IFMT, AT.*}`.
- No JSON parser is used here: `agents.field`/`unquote` are substring scanners (their module's job). Do not swap in
  `std.json` without checking truncated-line behaviour (the first line of a 512 KiB tail can be partial).

### Tests (7)
kidRows formatting/overflow/narrow; job output through `tools.liveText` (redaction, cut start, progress bar `\r` frames);
`wrap` code fences; preview withholds a key (uses a temp `XDG_STATE_HOME=/tmp/awl-test-pv-{pid}`, real session files);
status file seen before its first line is re-read (inotify + `flock` on a `.live` file); `wrap` breaks at spaces with
prefixes; `Out.text` strips ESC/BEL/C1 and cuts with `…` (`"abcdefgh"` in 5 cols -> `"abcd…"`, col 5).

### Strings the suites grep (tests/tui.py, e2e.sh) that come from dash
`BACKGROUND JOBS`, `NEEDS YOU`, `agents & sessions`, `allowed`, `done in`, `ended unexpectedly`, `needs you`,
`new agent`, `new conversation`, `not running`, `space expand`, `starting`, `stop background job`, `stopped after`,
`this folder`, `this session`, `timed out after`, `wants to`, `you stopped it after`, `.answer`.

### Size / risk
~1300 lines of Blood. **Medium risk**: lots of layout arithmetic and exact strings, but deterministic; depends on
`agents`, `tools`, `session`, `fit` being ported first. inotify struct parsing and `waitid` need the sys cluster.

---------------------------------------------------------------------------------------------------
## 3. `ui.zig` (3720 lines) — everything awl prints

### Purpose
The single output module. One-shot mode (`-p`) writes the answer to stdout and everything else to stderr; the
interactive mode prints inline (no alternate screen) with a **live region** at the bottom (thinking rows, running tool
row, kid rows, checklist panel, "WORKING" rule line, the prompt/draft) that is erased and redrawn around every piece of
scrollback output. It owns: the theme, the staged output pipeline and its routing (capture / full screen / "said"
buffer / live zone / held), streaming markdown-lite rendering of the reply, the reasoning views, tool-call rows and
diffs, approval questions, notes/warnings/errors, the turn status line, `/expand` storage, clipboard (OSC 52).

### File-level state (141 vars; grouped). All must become fields of one `Ui` struct.
**Flags (pub)**: `quiet` (tests), `color` (stdout is a tty), `no_color`, `oneshot`, `json_out`.
**Theme**: `Sgr{b:[24]u8,n}`; `th{accent,fg,red,green,yellow: Sgr}`; `theme_stamp: i64` (mtime ns of colors.toml).
**Output pipeline**: `ob:[8192]u8`, `on: usize` (staging buffer); `capture: ?*Buf` (pub, tests);
`prose_line: wrap.Wrap{.out = &emit}`; `out_col, out_esc, out_cp[4], out_cp_n, out_cp_len` (column tracker);
`row_log: ?*RowLog` (pub; `RowLog{cols:[32]usize, n}` — width of each printed row, for the owl animation);
`scene: ?*const fn() void` (pub; one-shot callback run before the next output); `holding` (pub), `held_out: Held`;
`row_buf: Buf(64<<10)`; `print_buf: Buf(1<<20)`; `redraw: ?*const fn() void` (pub; full-screen draw, set by tui);
`busy` (pub); `last_draw`, `draw_pending`.
**Layout memory**: `above: Entry{blank,row,open}` (pub; what the last printed block was, drives blank-line separation).
**Reply stream**: `bol=true`, `fence`, `ticks` (declared, never used: drop), `thinking`, `think_start`, `think_rows: ?usize` (pub),
`gist: Gist`, `think_view: ThinkView = .peek` (pub), `view: View = .normal` (pub), `thoughts: Buf(4<<20)`,
`thought_ends:[128]{end,ms}`, `thought_n`, `thought_open`, `thought_at`, `thought_t0`, `thought_hinted`,
`think_chosen` (pub), `thought_shown`, `think_c2`, `turn_t0`, `over`, `started` (pub), `reply: Buf(4<<20)` (pub),
`held_c2`, `raw_c2`, `stdout_tty: ?bool`.
**Markdown**: `lead=true`, `pend:[12]u8`, `pend_n`, `star`, `bold`, `code`, `heading`, `fence_bare`, `tbl: Buf(1<<20)`,
`tline`, `answer`, `remark`, `cline`, `cbuf: Buf(64<<10)`, `code_lang: lex.Lang`, `code_state: lex.State`,
`info:[24]u8`, `info_n`, `link:[400]u8`, `link_n`, `link_mid`.
**Live region**: `live`, `live_cur`, `live_col`, `live_size:[2]usize`, `live_over: Buf(1<<20)` (text of the live rows
above the cursor, as last drawn), `scrolled_off`, `pending: Buf(4<<20)` (scrollback output waiting for the next frame),
`floor` (pub; rows the last live area took: the next one is at least as tall so nothing jumps), `room_above`,
`live_t0`, `step_no` (pub), `draft: []const u8` (pub; owned by tui), `queued` (pub), `draft_changed` (pub),
`held: []const u8` (pub; a /command waiting), `prompt_rows: ?*const fn(*Buf, usize) usize` (pub),
`step_aside: ?*const fn() void` (pub), `rewraps: ?bool`, `sel_b:[48]u8`, `sel_hint`, `sel_until` (pub; status-line
hint), `last_frame`, `zone: Buf(1<<20)`, `zone_size`, `cursor_hidden`, `zone_was: Buf(1<<20)`, `frame_buf: Buf(8<<20)`,
`window:[2]usize`, `window_at`, `cursor_at: ?u64`. Constants `frame_ms = 33`, `resize_ns = 300 ms`, `answer_ns = 150 ms`.
**Retry**: `retry: ?Retry{why_b[160], why_n, try_no, of, until, t0, dropped}`.
**"Said" buffer** (the reply while it streams is held in the live zone until it is known whether it is the answer or a
remark before a tool call): `said: Buf(1<<20)`, `said_on`, `said_end`, `said_mark` (screen line to cut back to),
`said_above: Entry`.
**Plan**: `plan_b:[4096]u8`, `plan_n`, `plan_hidden` (pub), `plan_asked`; `subs`, `bgs` (pub).
**Kept output** (`/expand`): `kept: Buf(4<<20)`, `kept_at:[64]Kept{no,end,styled,answer}`, `kept_n`, `kept_no`.
**Tool call**: `tool_name[48]`, `tool_name_n`, `tool_text: Buf(1<<20)`, `tool_on`, `backgrounded` (pub), `tool_back`,
`tool_mine`, `tool_t0`, `calls`, `turn_plus`, `turn_minus`, `form_name[32]`, `form_n`, `form_bytes`,
`change: ?Change`, `change_rows: Buf(1<<30)`.
**Question**: `question: ?Question`, `next_ask: Question`, `ask_rows: Buf(1<<30)`.
**Misc**: `cwd: []const u8` (pub), `strip_b[4096]` (tests), function statics: `muted.S.b[72]`, `startProse.S.bar[96]`,
`outRow.S.b: Buf`, `toolOutput.S.b[48]`.

### Public API (every pub item)
Types: `RowLog`; `Entry = enum{blank,row,open}`; `ThinkView = enum{off,peek,full}`; `View = enum{compact,normal,detailed,behind}`;
`End = enum{done,stopped,failed,steps,deadline,budget}`; `Key = struct{key, short, long: []const u8}`;
`Question = struct{text, why="", once: []const Key = &.{}, wider: []const Key = &.{}, form: Form = .roomy, whole=false,
left_out=false, tall=false, printed=false, above: usize=0, hint="", t0: u64=0}` (`Form = enum{roomy,tight,least,none}` private).

| signature | contract |
|---|---|
| `themeTick() void` | reload theme if `colors.toml` mtime changed (one statx), then `askColors()` |
| `askColors() void` | if interactive+color+not captured: write `look.question()` (terminal colour query) to stdout |
| `loadTheme() void` | set fallbacks (accent `\x1b[34m`, fg `\x1b[39m`, red 31, green 32, yellow 33), then parse the theme file |
| `accent()/yellow()/red()/green()/fg() []const u8` | theme SGR; `""` when `!color or no_color` |
| `muted() []const u8` | `""` if `!color` else copy of `look.on(.quiet, .none, .{})` (**not** affected by `no_color`) |
| `plain() []const u8` | `"\x1b[0m"` if color else `""` |
| `sty(r: look.Role) []const u8` | `look.on(r, .none, .{})` if color else `""` |
| `sceneEnd() void` | run and clear `scene` |
| `hold(on_: bool) void` | start/stop holding output while the agents view covers the turn (below) |
| `write(s) void` | raw bytes to the terminal (`sceneEnd` first); held while holding and not full-screen; dropped when `quiet` |
| `gap() void` | ensure one blank line above what comes next (no-op in oneshot) |
| `drawNow() void` | call `redraw` now (marks `draw_pending` instead while holding) |
| `viewName(v) []const u8` | `"behind the scenes"` for `.behind`, else the tag name |
| `viewThink(v) ThinkView` | compact->off; normal->peek (off if `think_rows == 0`); detailed/behind->full |
| `setView(v) void`, `cycleView() void` | set view (+ think view); cycle compact->normal->detailed->behind->compact, set `sel_hint = "view {name}"` for 3 s |
| `newTurn() void` | forget last turn's thoughts; zero `calls`, `turn_plus/minus`; `turn_t0 = now`; `over=false` |
| `reasoning(s) void` | a chunk of model reasoning |
| `setThink(v) void` | change the thinking view (prints the backlog when going to `full` mid-thought) |
| `showThoughts() void` | `/think last` |
| `rowEnd(s, w) usize` | bytes of `s` for one row of `w` cols, broken after a word if possible (also used by diff.zig) |
| `rowsNow(c, cols) usize` | rows a line of `c` columns takes now: 1 unless the terminal rewraps, else `max(ceil(c/cols),1)` |
| `clearUp(b, up) void` | `up>0`: `"\x1b[{up}A\r\x1b[K\r\n\x1b[J\x1b[A"`; else `"\r\x1b[J"` |
| `takeDownIn(b) void`, `takeDown() void` | erase the live area (into `b` / to stdout; `takeDown` first flushes a pending frame that ends in `\n`) |
| `startTurn() void`, `endTurn() void` | `busy=true; turn_t0=now; over=false; frame()` / close message, drop retry, final frame, `busy=false; turn_t0=0; step_no=0` |
| `liveStart() void` | `live_t0 = now` (a new wait starts) |
| `tick() void` | periodic: full-screen -> `drawNow()`; zoned -> `frame()` |
| `askCursor() void`, `cursorDue() bool` | send `look.cursorQuestion()` (cursor position report) and whether its answer is still awaited (150 ms) |
| `region(b, w, open, rows) [2]usize` | compose the live region into `b`; returns (row of the prompt line, cursor column) |
| `retrying(why, no, of, ms) void`, `retryOver(ok: ?bool) void` | model request retry state and its closing row |
| `cellsOf(s) usize` | display columns: escape sequences 0, bytes < 0x20 0, multi-byte via `screen.cells` |
| `runLabel(b, start, n_subs, n_agents) []const u8` | e.g. `" · ◆ 2 subagents, 1 job running · ←"`; `""` when nothing runs |
| `togglePlan() bool`, `showPlan() bool`, `clearPlan() void` | checklist visibility / print whole / forget |
| `keepOutput(text, styled, cut_) usize` | store output for `/expand`; returns the current number (`kept_no`) |
| `content(s) void` | a chunk of the reply text |
| `plainText(out: []u8, s) usize` | sanitize to plain text (whole escape sequences removed, tabs expanded, bad UTF-8 -> `?`) |
| `forming(name, bytes) void` | the model is writing a tool call (`► name … N KB` live row) |
| `endMessage() void` | end of an assistant message |
| `userTool(command) void`, `tool(name, text) void` | a tool call starts (`userTool` = the user's `!cmd`) |
| `diff(path, old: ?[]const u8, new, asked: bool) void` | register the change a write/edit makes (drawn with its row) |
| `toolOutput(text, ok, ms) void` | a tool call ended: its ledger row and what follows it |
| `background(text) void` | `[background ...]` notices: one row per ended job/agent |
| `requestFacts(r: struct{purpose, in, cached, out: u64, estimated, limit, ms, first_ms: ?u64, last_ms, failed: ?[]const u8}) void` | "behind the scenes" row per model request |
| `status(end: End, secs: f64, files: usize, extra) void` | the closing rule line of a turn |
| `interrupted() void` | oneshot only: note `interrupted` |
| `err(fmt, args)`, `warn(fmt, args)`, `note(fmt, args)`, `noteAs(short, fmt, args)`, `raw(s)` | error (`✗`), warning (`!`), muted note (paths shortened unless `short=false`), one line as given |
| `clipboard(text) void` | OSC 52: `"\x1b]52;c;" + base64(text in 12288-byte pieces) + "\x07"` |
| `lastCodeBlock(s) ?[]const u8` | body of the last closed ``` block |
| `expand(no) void` | `/expand [N]` |
| `shorten(s, out) []const u8` | remove `"<cwd>/"`, a bare `<cwd>` followed by end/space/newline/quote becomes `.` |
| `plainAscii(s) bool` | all bytes in 0x20..0x7e |
| `invisible(c: u21) bool` | code points drawn as nothing/space or bidi controls (used by fit.zig) |
| `askRows(out, s, w) usize` | a command/question spelled out and wrapped (also used by dash) |
| `ask(q)`, `askKeys()`, `askHint(s)`, `askWhole()`, `asking() bool`, `offers(key: u8) bool`, `answered()` | approval question lifecycle |
| `userEcho(text) void` | print the user's message as a tinted block |
| pub vars | `quiet, color, no_color, oneshot, json_out, capture, row_log, scene, holding, above, redraw, busy, think_rows, think_view, view, think_chosen, floor, step_no, draft, queued, draft_changed, held, prompt_rows, step_aside, sel_b, sel_hint, sel_until, plan_hidden, subs, bgs, started, reply, backgrounded, cwd` |

### The output pipeline (the heart; port this first and exactly)
```
print(fmt,args) -> put(s) -> [prose_line.feed(s) if a prose row is open] -> emit(s) -> ob[8192] (auto-stash when full)
flush()/paint()/stash(fd): trackCol(bytes) ; route(fd, bytes)
route(fd, s):
  capture != null      -> capture.add(s)                                   (tests)
  screen.on            -> screen.feed(s); requestDraw()                    (full screen)
  said_on              -> said.add(s); if zoned() later()                  (reply held in the live zone)
  zoned()              -> if pending.len + s.len > pending.cap frame(); pending.add(s); later()
  holding              -> held_out.add(s)
  quiet                -> drop
  else                 -> sceneEnd(); step_aside?(); floor -|= count(s,'\n'); sys.show(fd, s)
```
- `emit` stashes to **stderr in oneshot, stdout otherwise** when the 8 KiB buffer fills; `stash(fd)` with an explicit
  fd is used at call ends (`err` stashes to stderr).
- `zoned() = color and (busy or live) and !oneshot and !quiet and capture == null and !screen.on and !holding`.
- `put` gives bytes to `wrap.Wrap.feed` while `prose_line.on` (it returns how many bytes it consumed; the rest goes to
  `emit`). `Wrap` (wrap.zig, another cluster) word-wraps prose at `ledger.measure(termCols)` with a hanging bar
  `"{indent}{quiet}│{reset} "` for quotes; it is started by `prose(indent)`/`startProse(w, term, indent)` and ends itself
  at `\n`/`\r`. In full-screen mode no wrapping is done here: `prose` emits `screen.prose_mark` and screen wraps at draw time.
  With `!color`, `prose()` is a no-op (returns before writing the indent!) — plain output has no indent.
- `trackCol` keeps `out_col` (tab stops of 8, wide chars via `screen.cells`, CSI/OSC skipped; OSC ends at BEL **or any
  `\`**) and logs each row's width into `row_log` at `\n`.
- `sep(next: Entry)`: `if said_end settleSaid(.answer)`; print `\n` unless `above == .blank` or both are `.row`; `above = next`.
  This is the whole vertical-spacing rule: consecutive ledger rows touch; open blocks get one blank line.
- `begin()` = `closeMessage(); settleSaid(.answer)` — called at the start of almost every pub printing function.

### Held output (`hold`, `Held`)
While the agents view is up during a turn nothing may be written. `hold(true)`: `stash(stdout); takeDown(); holding = true;
held_out.add(pending); pending.truncate(0)`. `hold(false)`: `holding=false`; collect `held_out.out(&o)`; full-screen ->
`write(o); drawNow()`; else `route(stdout, o)` and `frame()` if zoned.
`Held`: `head` and `tail` of 512 KiB each, `total`, `cut`. `add`: fill head first (only while tail is empty and not cut);
if `tail.len + s.len > half`: keep the newest `min(tail.len, half/2 -| min(s.len, half/2))` bytes of tail, and only the
last `half/2` of `s`; `cut = true`. `out`: not cut -> head+tail; cut -> head up to its last `\n`, then
`"\x1b[0m\x1b]8;;\x1b\\{muted}… {KB} KB not shown (/expand / the session view){reset}\r\n"` with
`KB = (total - a.len - b.len + 1023)/1024`, then tail from after its first `\n` (whole if it has none). Frees and resets.

### The live region: `frame`, `frameNow`, `region`, `stage`, `stateLine`
`paint()`: `stash(stdout)`; full-screen -> `requestDraw()` (30 ms throttle via `last_draw`/`draw_pending`); not zoned ->
return; `now >= last_frame + 33 ms` -> `frame()` else `later()`.
`later()`: unless a settle for `frame` is already due, `sys.settle = &frame; sys.settle_at = max(last_frame + 33 ms, now + 1)`.
`frame()`: detects window size changes (`window`, `window_at`); when not `live`, not `busy`, or `pending` is over half
full -> `frameNow()`; while the window is still moving (< 300 ms since the last change) or the size differs from the one
the live area was drawn at, it **asks the terminal where the cursor is** (`askCursor`, CPR via `look.cursorQuestion()`,
answer parsed by `look.take` into `look.cursor_row`) and defers through `sys.settle_at` (`window_at + 300 ms` or
`cursor_at + 150 ms`); otherwise `frameNow()`.

`frameNow()` (ui:1067-1170), step by step:
1. `stash(stdout)`; cancel a pending settle of `frame`; `draft_changed = false`; return if `!zoned()`; `last_frame = now`.
2. `h = termRows; w = termCols -| 1`. If `said_on` and `said` has more than `clamp(h/3, 4, 14)` newlines -> `settleSaid(.answer)`.
3. `p = pending`; `done` = index after its last `\n` (complete lines go to the scrollback now; the partial last line
   stays in the zone). `sceneEnd()`.
4. If `live and live_size[1] != w+1` (width changed): `cut_off = cutOff()`; `room_above |= cut_off`;
   `floor = cut_off ? h : room_above ? liveUp(w+1)+2 : 0`. `printed` = rows of the complete lines (`rowsOf(l, w+1)`, the
   split yields a final empty piece counted as 1 row) and `floor -|= printed - 1`.
5. Build `zone`: when `busy`: for each of `p[done..]` and `said` (if on) with any visible cells: the text then
   `"\x1b[0m"` (if it ends in `\n`) or `"\x1b[0m\n"`; then `cur = region(&zone, w, open = zone.len > 0, floor)`.
   When not busy: just `p[done..]`.
6. `o = frame_buf` starts with `"\x1b[?2026h"`. **If `done == 0 and live and zone == zone_was` return (nothing changed).**
   (`zone_was` updated by a `defer`.)
7. `up = live ? liveUp(w+1) : 0`. If `done > 0 or !busy`: `clearUp(o, up)` if live else `\r`; then `p[0..done]`. Else:
   `"\x1b[{up}A"` if `up > 0`, then `\r` (redraw in place, diffing rows).
8. `if live and done == 0 keepScrolledOff(h, w+1) else { scrolled_off = 0; live_over.truncate(0) }`. `live = busy`.
9. Busy: `"\x1b[0m\x1b[?7l"` (no autowrap). Split `zone` on `\n`; `skip = (newlines+1) -| (h -| 1)` rows are dropped from
   the top if the zone is taller than the window. `same = done == 0 and up > 0 and skip == 0 and zone_size == {h,w}`:
   then rows are diffed against `zone_was`: a row is rewritten (`"\x1b[K" + row`) unless it is "closed" context, "own"
   (ends with `0m` or has no ESC), equal to the old row, and not the last row. Rows joined by `"\r\n"`.
   `live_cur = min(cur[0] -| skip, rows-1)`; `live_col = min(cur[1], w)`; `live_size = {h, w+1}`; `cursor_at = null;
   look.cursor_row = null`; `live_over` = the first `live_cur` rows, each clipped to `w+1` cells, `\n`-terminated.
   Then `"\x1b[J\x1b[?7h"`, move up `rows-1-live_cur`, `\r`, `"\x1b[{min(cur[1], w)}C"` if `cur[1] > 0`; `floor = rows`.
   Not busy: `o.add(zone)`.
10. Cursor visibility: hidden (`\x1b[?25l`) exactly while a question is up; `\x1b[?25h` when it goes.
11. `"\x1b[?2026l"`; `sys.show(stdout, o)`; shift `pending` left by `done`; `pending.truncate(busy ? rest : 0)`.

`liveUp(cols)`: rows between the live area's top and the cursor now = `min(rowsOver(live_over[from..], cols), h -| 1)`
where `from = scrolled_off` if `live_size == {h, cols}` else 0. `rowsOver(text, cols)` = `(terminalRewraps ? live_col/cols : 0)`
+ sum of `rowsOf(l, cols)` over every `\n`-terminated line. `rowsOf(l, cols)`: 1 if the terminal does not rewrap, else the
count of `clipCells` chunks. `terminalRewraps()` (cached): `TMUX` set, or (`XTERM_VERSION` unset and `TERM != "linux"`).
`keepScrolledOff`, `cutOff`, `cursorRow`, `rowBytes`: bookkeeping for rows the terminal scrolled off the top after a
resize (pinned by test "liveUp: ..." — port that test verbatim, it is the spec).

`region(b, w, open, rows) [2]usize` (also called by tui in full-screen with `open=false, rows=0`):
`h = termRows -| 1`; a leading `\n` if (question ? `form == .roomy` : `open or above == .open`); `stage(b, w)` (if it adds
nothing the lead is removed); `have` = newlines so far; `foot` = `stateLine` (unless `over`) + if `prompt_rows` set and
(no question or `have + 3 <= h`): `\n` + `prompt_rows(&foot, w)` (returns the cursor column); `n` = foot rows;
`gap_ = (h > 11 and have + n < h and (above != .blank or b.len > 0))`; `spare = min(rows, h) -| (have + n + gap_)`;
`room_above &= spare > 0`; if `room_above` the spare blank rows go **above** the stage, else below it (after the gap);
returns `{newlines before foot + (prompted ? 1 : 0), col}`.

`stage(b, w)` (what is above the rule line), in priority order: question -> `askBlock`; retry -> ledger row
`{mark "!", role .you, verb "model", text why}`; thinking -> `thoughtRows`; tool running -> the call row with
`mark "►"`, role `.live`, text_role `.strong`, `ms`, `clock = true`, and after 1 s with `tools.running.on` a result
`"no output yet"` / `"{n} line{s} so far"`, then `previewRows`; a forming call -> row `{mark "►", verb (bash -> "run"),
text "…", result "{kb} KB" if kb > 0}`. Then always `dash.kidRows(b, w, min(max(h/4, 2), 12, h -| (rows_so_far + 6)), "\n")`
and `panel(b, w)` (the compact checklist).

`stateLine(b, w)`: word/role/since: question -> `NEEDS YOU`/.you/`q.t0` (+ ` · {hint}`); retry -> `RETRYING`/.you,
` · try {no} of {of}` + ` in {s}s` (`(until-now)/1s + 1`); else `WORKING`/.live with ` · step {n}`, when thinking
` · thinking` (only if view != peek) and ` · ~{tokens} tokens` (hundreds = bytes/400: `<10` -> `~{h}00`, else
`~{h/10}.{h%10}k`), ` · last output {s}s ago` (tool output silent >= 10 s), ` · table, {n} rows` (`tbl` newlines - 2).
Then ` · ☰ {done}/{all}` (plan hidden and unfinished), `runLabel(" · ◆ ", subs, bgs)` (not at a question),
` · {n} queued`, ` · then {held[0..40]}`. The leading ` · ` is stripped. Time = `ledger.clock(secs since)` (since =
`turn_t0`, or `tool_t0` when 0). Drawn by `ruled(b, min(ledger.measure(w+1), termRows > 8 ? 103 : 40), word, role, chip=true, about, time)`.

`ruled(b, m, word, role, chip, about, clock)`: chip: `"  {look.chip(role)} {word} {reset}"`; no chip:
`"   {faint}── {bold role}{word}"`; then `"{quiet}{" " or " · "}{about}"` (space after a chip, ` · ` otherwise; nothing if
about is empty); cut to `m -| (m < 24 ? 1 : 10)` cells; then `" {faint}"`, `─` while `col + 7 < m`, `{quiet}`, spaces while
`col + time.len < m`, `{time}{reset}` (no time when `m < 24`).

### Reasoning (`reasoning`, `Gist`, `thoughtRows`, `printThought`, `endThinking`, `showThoughts`)
- `reasoning(s0)`: nothing in oneshot. Leading whitespace of a new thought trimmed. All text appended to `thoughts`
  (cap 4 MiB) with `thought_at/thought_t0` marking the open thought. Without colour: nothing shown. Else `retryOver(true)`,
  start thinking (`gist.start()`; if the reply had started: `breakLine(); settleSaid(.remark)`; `full` -> `sep(.open)`),
  `gist.feed(s)`, `full` -> `printThought(s)`, `paint()`.
- `Gist` (peek view): splits the stream into sentences. `char(c)`: `\n` ends the part; control bytes/DEL -> space;
  a C1 control (0xC2 + 0x80..0x9F) removes the 0xC2 and becomes a space; spaces collapse; at a space, `sentenceEnd(part)`
  ends it; a full 240-byte part is cut after a word (searching back to the half), else after a whole character minus one;
  after appending bytes 0x82/0x81/0x9F check for the CJK enders `。` `！` `？`. `end(k)`: trim, strip leading `#`, `>`,
  space, `- `, `* ` markers, drop `**`, count "words" (alphanumeric bytes or >= 0x80) and only keep it as `next` when
  `words > 2`. `step(now)`: move `next` into the ring `said[64]` at most every 2 s (`step_ns`). `newest()`.
  `sentenceEnd(s0)`: trim trailing `"')*\`` ; `len >= 16`; ends with `!`/`?`, or `.` where `s[len-3]` is neither `.` nor space.
- `thoughtRows(b, w)`: only in peek while thinking, `room = thinkRoom()` (`min(think_rows orelse clamp(h/6, 3, 8), h -| 8)`),
  `w >= 24`. `ww = ledger.measure(w+1) - 12`. Picks the newest sentences that fit `room` (each 1 or 2 rows), prints
  `" {live}► {quiet}thinking "` then each sentence in `thoughtStyle()` (quiet italic), at most `min(room, 2)` rows per
  sentence with `…` when cut, continuation rows indented 12 spaces; an empty first row ends with `{reset}\n`.
  Test pins `" ► thinking \n"` and `" ► thinking one is short and fits.\n            two two..."`.
- `printThought(s)` (full view): thought style, each line prefixed by `prose("   ")`, control bytes/DEL/C1 dropped (C1
  split across chunks handled by `think_c2`), tab -> space; 256-byte chunk buffer flushed when `n + 2 > len`.
- `endThinking()`: records `thought_ends[n] = {end, ms}` (max 128); `thinking=false`; in full view ends the line; nothing
  more in compact+off, or when `ms < 1000` and not full; else a ledger row `{verb "thought", text gist.newest() (peek) or
  "", text_role .quiet, italic, ms}` with result `"Ctrl-O shows more"` the first time only (not in full, not if the view
  was chosen explicitly).
- `showThoughts()`: `no thoughts this turn`; else per thought a row `{verb "thought", text "{i} of {n}", ms}` and its
  lines indented 5 (`prose("     ")`, `.text`, `putSafe`); then `… cut: only the first {d} MB of a turn's thoughts are kept`
  if the buffer is full; then `end of the thoughts`.

### The reply: `content`, `plainMd`, `md`, `inline_`, tables, code, links
- `content(s0)`: trims leading whitespace until `started`; first chunk resets `reply`; `reply.add(s)`; `retryOver(true)`;
  `endThinking()`. First chunk (interactive): settle any previous said buffer; `said_above = above`; if `color and busy and
  capture == null`: `stash; said_on = true; said.truncate(0); said_mark = screen.lineCount() -| 1`; `sep(.open)`;
  `answer = true; remark = false`. **Oneshot**: unless `quiet` or `json_out`, write to stdout directly — through
  `writeSafe` if stdout is a tty, raw otherwise; `bol = last byte is \n`; return. Else `plainMd(s); paint()`.
- `settleSaid(as)`: `.answer` -> route the said bytes to the scrollback (nothing to do in full-screen: they are already in
  the transcript); `.remark`/`.dropped` -> in full-screen `screen.cutTo(said_mark)`; `above = said_above`; dropped stops
  here; remark: `sep(.open); remark = true; plainMd(reply.items())` (re-render the whole reply in the remark style: no `●`
  colour emphasis, `.text` instead of `.strong`), and `closeMessage()` if the message had ended.
- `plainMd(s)`: no colour -> `putSafe(s)`. Colour: per byte, drop C0 (except `\n`, `\t`), DEL and C1 controls (0xC2 lead
  held in `held_c2` across chunks), feed the rest to `md(c)`.
- `md(c)` — byte-at-a-time markdown-lite with a 12-byte line-start hold (`pend`). Order of checks: table row collection
  (`tline`); table end (`lead and pend_n == 0 and tbl.len > 0 and c != '|' and c != ' '` -> `flushTable()`); code line
  collection (`cline`, buffer 64 KiB, flushed early at `cap - 4` unless mid-UTF-8); `\n`: a rule if the held text is >= 3 of
  the same `-`/`*`/`_` (prints `"   " + faint + "─" x min(width() -| 3, 60) + reset`), else `flushPend()`; `endLine()`;
  newline unless this was a fence line (`fence_bare`), where an opening fence sets `code_lang = lex.langOf(first word of
  info trimmed of " {.}")`; fence info bytes are swallowed (24 max); not `lead` -> `inline_(c)`; else append to `pend` and
  `classify(pend, fence)`:
  - `wait` (undecided; flushed as text when the 12-byte hold fills), `heading` (`#{1,6} `: sets `heading`, `lineStart()`,
    indent), `bullet` (`- `/`* `/`+ ` -> indent + quiet `•` + restyled + space, then the held remainder through `inline_`),
    `done`/`todo` (`- [x] `/`- [ ] ` -> ok `✓` / quiet `○`), `table` (line starts with `|`: collected into `tbl`),
    `quote` (`> ` -> quiet `│`), `fence` (a line of >= 3 backticks toggles `fence`), `text`.
  - `classify` rules to keep exactly: all-backticks < 3 waits; inside a fence everything else is `text`; `#` run without a
    following char waits up to 6 then text; `-`/`*`/`+` alone or repeated waits (maybe a rule); `- [` waits until the box is
    decidable; `>` alone waits; `>x` is text.
- `lineStart()`: the first line of the answer gets `prose(" ")` + live `●` + restyled + space; other lines `prose("   ")` +
  `restyled()`. `restyled()` = `look.on(heading ? .live : remark ? .text : .strong, .none, {bold: heading or bold})`.
- `inline_(c)`: `[text](url)` links are held (400 bytes max) and printed as OSC 8:
  `"\x1b]8;;" + putSafe(url) + "\x1b\\\x1b[4m" + putSafe(text) + "\x1b[24m\x1b]8;;\x1b\\"`; anything that turns out not to be
  a link is printed as typed (a space in the URL part aborts). Backtick toggles `code` (`sty(.code)` / `restyled()`);
  `**` toggles bold (with colour: `restyled()`; without: `\x1b[1m`/`\x1b[22m`); a single `*` is held one byte (`star`).
  Inside a fence bytes pass through.
- `endLine()`: flush link, pending `*`, `reset()` unless `lead` or `fence`; clear heading/bold/code.
- `flushCode()`: prints one code line as `"     "` + `diff.code(&row_buf, line[at..end], room, code_lang, &state, .text,
  .none, null, false, color)` (syntax-highlighted, from diff.zig/lex.zig) + reset + `\n`, in chunks of `room =
  max(termCols -| 6, 8)` columns (full-screen: one chunk, screen wraps), then `lex.skip(line, code_lang, &code_state)`.
- `flushTable()`: parse rows (split on `|` after trimming spaces and outer pipes; max 16 columns else `rawTable`); rule
  rows (`isRule`: only `-` after trimming spaces and colons) set right-alignment (`---:` and not `:---:`); widths =
  `cellWidth` (cells minus backticks and asterisks); `avail = termCols -| (3 + 2*(ncols-1) + 1)`; shrink the widest column
  one cell at a time, never below 8 -> if impossible `tableRecords`; print each row as one or more screen lines
  (`wrapPiece` per cell), `"   "` + bold strong (header) / strong + cells padded with 2 spaces between (right-aligned
  cells get the padding in front) + reset; after the header a faint rule of `total - 4` `─` where `total = 2 + sum(w + 2)`.
  `tableRecords`: first cell bold on its own row (`prose("   ")`), then `"     {quiet}{header}:{reset} {cell}"`.
  `rawTable`: rows as sent with a 3-space prose indent.
- `closeMessage()`: marks `said_end`, `started = false`, `form_n = 0`, `endThinking()`, flushes table/code/pend/line, closes
  an open fence (reset), `answer = false`, `raw_c2 = false`, ends the line (oneshot: a `\n` straight to stdout unless
  quiet/json), stashes. `endMessage()` = `closeMessage()` + `later()` if zoned. `breakLine()` = same flushes mid-message.

Expected renderings (tests, colour stripped) to keep byte-for-byte:
```
"# Title\n- item **bold** and `x`\n```zig\nconst a = 1; // **no**\n```\nplain * star\n#include\n"
 -> " ● Title\n   • item bold and x\n     const a = 1; // **no**\n   plain * star\n   #include\n"
"| a | long name |\n|---|:---:|\n| `x` | **y** |\nafter\n> q\n```\n| raw |\n```\n"
 -> "   a  long name\n   ────────────\n   x  y\n ● after\n   │ q\n     | raw |\n"
"-\n2 * 3 = 6*\n" -> " ● -\n   2 * 3 = 6*\n"
"a\n\n```\nx\n\n  y\n```\nb\n" -> " ● a\n\n     x\n\n       y\n   b\n"
table with wide chars -> "   Test   OK     Time\n   ──────────────────\n   解析   ✅        7\n   lexer  ❌ 🚀   120\n"
```

### Sanitizers (security-relevant: keep exactly)
- `putSafe(s)`: drops bytes `< 0x20` except `\n` `\t`, `0x7f`, and the 2-byte C1 controls `C2 80..9F`. (Only the ESC byte of
  an escape sequence is removed: `"a\x1b]52;c;xx\x07b"` -> `"a]52;c;xxb"`.)
- `writeSafe(fd, s)`: same for oneshot-on-tty, with `raw_c2` carrying a trailing lone `0xC2` to the next chunk.
- `plainText(out, s)`: removes whole escape sequences via `escapeEnd` (CSI params 0x20..0x3f + final 0x40..0x7e; OSC/DCS/
  SOS/PM/APC `] P X ^ _` to BEL or `ESC \`, at most to end of line; other ESC + intermediates 0x20..0x2f + final
  0x30..0x7e), tabs to 8-column stops, valid multi-byte code points >= U+00A0 kept, C1 dropped, invalid bytes -> `?`.
  Test: `"\xff漢\xe6\xbc"` -> `"?漢??"`.
- `invisible(c)`: exact code-point ranges at ui:3047-3049.
- `spell(b, s)` (for approval questions — nothing may be hidden from the user): runs of > 40 spaces/tabs -> `[N spaces]`
  (tabs otherwise 4 spaces); more than 2 blank lines -> `\n[N blank lines]`; other characters through
  `fit.spelled(s, i, &buf)` which spells invisible/control/invalid ones as `\u{1b}`, `\u{202e}`, `\x{ff}`.
- `wrapCommand(out, line, room)`: wraps a shell command at spaces and, when the line is too long, **between commands**: before `&&`,
  before a `|` not preceded by `|` or `>` (so also before `||`), after `;` (not `\\;`, not `;;`) and after a lone `&`
  (not `&&`, `>&`, `<&`, `|&`, `&>`) (`startsCommand`), never inside quotes, never splitting a backslash escape; first
  row prefixed two spaces, continuations `↳ `; widths by `cellsAtMost` (1 for ASCII and 2-byte sequences with lead < 0xCC,
  else 2). Tests pin 7 cases (ui:3699-3705), e.g. `askRows(w=18, "make a && git push; echo 'a; b' | cat")` ->
  `"  make a \n↳ && git push; \n↳ echo 'a; b' \n↳ | cat\n"`. `askRows` uses `room = max(w, 10) - 3`.

### Tool calls: `tool`, `callRow`, `diff`, `toolOutput`, `background`
- `tool(name, text)`: `tool_back = backgrounded; backgrounded = false`; a 160-byte one-line summary (newlines -> spaces)
  goes to `agents.activity(name, summary)`; `closeMessage(); settleSaid(.remark)`. **Oneshot**: prints to stderr
  `"{accent}▸ {name}{reset} "` + `putSafe(summary cut to termCols -| (name.len+4))` + `…` if cut + `\n`. Interactive: stores
  name (48) and text (redacted in place when `redact.on`), `tool_on = true`, `dropChange()`, timers, `paint()`.
- `callRow(b) ledger.Row`: `verb = name`, `text = first line`, `more = "and {n} more line{s}"`. Then: write/edit with text
  ending `)` -> strip the trailing ` (...)`; bash -> verb `search` (if `ledger.isSearch(text)` and single line) else `run`;
  user's command -> `you ran`; `tools.verdict.status == .unknown` -> verb `call`, text = name; `todo` -> `plan`;
  `server__tool` (MCP) -> verb = part before `__`. Background (`&` prefix) drops the `&`.
- `diff(path, old, new, asked)`: nothing in oneshot. For inputs over 1 MiB only the differing region +- 64 KiB (aligned
  to line starts) is kept; `first` = line number of the kept start. `for_approval = asked and (tools.mode == .ask or
  tools.isGuarded(path))`. Stores copies (+ redacted copies when `redact.on`; `masked_new` not for approval: the user must
  see exactly what is written). If not for approval: draws now via `diff.draw(...)` (`context` 3 in detailed views else 1;
  `rows = maxDiff(new, asked)` = unlimited in full views, `clamp(termRows/2, 14, 40)` if asked, 0 compact, 8 new file, 14
  edit), and when rows were hidden keeps the whole drawing for `/expand` (`c.no`).
- `toolOutput(text, ok, ms)` (ui:2549-2726; the largest decision tree; port branch by branch). Summary:
  1. `begin(); calls += 1; tool_on = false`; at exit clear name/text, `tools.said_to = null`, `dropChange()`, `flush()`.
  2. Leading `[background ` notices up to `tools.own_at` -> `background(head)`.
  3. A successful todo call (`text` starts with `tools.todo_marker` = `"Checklist (current):"`) -> `setPlan`, keep, and
     `checklist()` unless compact.
  4. Split `text[head..said_to]` = body (trailing newlines trimmed) and `notes_` (awl's own bracketed notes; boundary
     `tools.said_to`). Failed `agent`: drop the trailing `\n[subagent: ...` line. `verdict` from a closing line
     (`closing(l)`: `[exit N]` -> `exit N`; `[timed out after ...;...]` -> up to the `;`). bash `(no output)` -> empty body.
  5. Refused/declined/skipped (`tools.verdict.status`) and not the user's own: mark `■`, role `.you`, result
     `you said no` / `stopped` / `not run`; for `.refused` also print the change and the first body line.
  6. Otherwise mark/role/result: failed search with `exit 1` and no output -> `no matches` (mark stays `·`); failed -> `✗`
     `.bad`, result = verdict or `failed` (bold); a change -> `+` (new, `.ok`, `new file, N line(s)`) or `±` (`.live`,
     `[N places  ]+P −M` — note the minus is U+2212); else `&` (background / timed-out bash), `·` (looked: non-bash or
     search, `.quiet`), `✓` (`.ok`); `agent` -> `✓`/`&`; result = `resultOf(name, body, total, buf)`.
  7. View `behind` appends `"[, ]~{(len+3)/4} tokens"`.
  8. `open` (block with lines under it vs a bare row) rules at ui:2668-2670; `sep(open ? .open : .row); printRow(r)`.
  9. What follows: whole command in full views; the change's diff (`printChange`: rows + `     … N more row(s) · /expand K`);
     full views: all body lines (+ notes not being closings); ok and not mine: only awl's notices (`notice(l)`: lines
     starting `[background `, `[still running after`, `[a process it started`, `[sandbox stopped`, `[awl `), with
     "still running" rewritten to `now as job {N} in the background, still running`; the user's command: last
     `clamp(termRows/3, 8, 20)` lines (+ `more`); a failure: the lines `ledger.matter(body, &[6]usize)` picks, then
     `     {shown} of {total} lines · /expand {no}`.
  `resultOf`: `agent` -> `subFacts` (`[subagent: N requests, T tokens in, O out; ...]` -> `N request(s) · ↑{T} ↓{O}` using
  `agent.fmtTokens`); background start -> `job N in the background` / `agent N in the background` (suffix dropped when
  `termCols < 60`); `read` with a `[lines a-b of n; ...]` note -> `lines a-b of n`; bash whose last line is <= 64 bytes,
  <= 32 cells, non-blank and not a search -> that line (`plainText`); else `N line(s)`.
- `background(text)`: oneshot -> one note. Else for each `[background ...]` record matched by `tools.endAt(rest)` (which
  returns `*End{id, code, how: exited|stopped|ended|done|failed, agent, line_b, line_n, ms}`; the id is zeroed once shown):
  a row `{mark ■/✗/✓, role .you/.bad/.ok, verb "job N"/"agent N", text first line, result "exit N"/"stopped by you"/
  "ended"/"done · /expand"/"failed · /expand", ms}`; an agent's answer text is kept for `/expand` with `answer = true`
  (rendered as markdown there). Unmatched text becomes a note.
Expected ledger rows (tests at ui:3565-3607; widths come from ledger.zig at 80 columns) — keep byte-for-byte:
```
 · read     a.zig                                               10 lines
 ✓ run      make                                                all good
 ✓ run      make  and 1 more line                                2 lines
 · search   rg x                                              no matches
 ✗ run      make                                                  exit 2
     b: error: x
     done
     2 of 4 lines · /expand 1
 ✓ agent    look                                   1 request · ↑1.2k ↓10
 & run      sleep 9                              job 3 in the background
 ✗ !        ls                                                    failed
 ✗ job 990  make                                                  exit 2
 ✓ agent 2  look at it                                    done · /expand
```
- `keepOutput(text, styled, cut_)`: ring of 64 entries in a 4 MiB buffer; when full the older half is dropped (bytes
  shifted down); numbered only when `cut_` (the number shown in `/expand N`). `expand(no)`: `no tool output yet`;
  `no output {d}: it was not cut, or is too old`; `(no output)`; an agent answer re-rendered through `plainMd` (minus the
  `[subagent:` line); styled text as is; else lines indented 5 through `putSafe`.

### Plan / checklist
`setPlan(text)`: body after the marker, minus a trailing `\n(` summary line, max 4096 bytes; lines look like `[x] text`
(`l[1]`: `x` done, `>` doing, `-` skipped, space todo; text at `l[4..]`). `planCounts()` -> `{finished, all}`.
`checklist()`: row `{mark ✓ when all done else ·, verb "plan", text current item, result "{a} of {b} done[ · Ctrl-T]"}` and,
when whole (asked, or full view and not hidden), each item `"     {role}{✓|►|–|○} {role}{text cut to width -| 7}{reset}"`.
`panel(b, w)` (live region): `"     {ok}✓ {quiet}{n} done{reset}"`, then up to `min(clamp(h/6, 4, 10), h -| (8 + rows))` open
items (`►` live/strong for the one in progress, `○` quiet/text), then `"       {quiet}… {n} more{reset}"`.

### Questions (approval prompts)
`ask(q)`: `begin()`; copy into `next_ask` (keeps `t0`, `hint`, `whole`, `printed` of a question already up); `askMake`
builds `ask_rows`; if it says print: `sep(.open); put(ask_rows); flush()`. `askKeys()`: `question = next_ask` then redraw
(the key rows live in the live region). `askHint`, `askWhole` (`s`: show the whole change), `asking()`,
`offers(key)` (`n` always; `y` unless form none; `s` only when something was left out; others only in roomy/tight),
`answered()` (clear question, drop change and buffers, `tool_t0 = now`).
`askMake(q, w) bool` (ui:3241): `inside = ledger.measure(w+1) - 1`; text rows via `askRows`; the change drawn at
`inside + 1` columns (`rows = whole ? unlimited : maxDiff(new, true)`); title row `"? "` + one of
`Make {path}?` / `Change {path}?` (file tool, one plain-ASCII row, `cells + 30 <= inside`), `Run this command line?`,
`Run this script of {n} lines?`, `Use this tool?`, `Make this file?`, `Change this file?`, then `  +P` / ` −M` in the
`ask_head` tint; `why` wrapped under it; the text rows (continuations marked `↳ `); the diff rows prefixed `{you}▌{reset}`;
a "left out" line `    … {n} more row(s) not shown[, ]{n} long line(s) cut · s shows them`. Then picks the form:
`roomy` or `tight` if `above + keyRowCount + 5 <= room` (returns false: everything is drawn in the live region);
otherwise `tall`: the question text is printed once into the scrollback (return true) and only the key rows stay live
(`tight`, then `least`); `none` when `w < 11` or nothing fits (`askBlock` then shows ` window too small: make it larger` /
` window too small` / `too small`).
`askRow(b, s, role, tint, w)`: `"{look.on(.you, tint)}▌{look.on(role, tint, bold if ask_head)}" + s`, tint fill to
`ledger.measure(w+1)` (`tintRest`: `\x1b[{n}X` erase-chars normally, real spaces in full-screen/capture), `reset`, `\n`.
`keyRows`: when tall `↑ {above-1} rows: scroll up[ (PgUp)] as far as they are kept`; roomy adds blank tinted rows; `once`
keys on one row if they fit (`keyGroup` with caps `"  {cap style} {key} {text style} " + label`), the synthetic
`s  show the whole change`, then the `wider` keys (one per row in roomy).

### Smaller printers
- `userEcho(text0)`: `begin()`; blank line unless `above == .blank`; `above = .open`. A `/cmd` or `!cmd` one-liner or no
  colour: `" {live}›{reset} " + putSafe(text) + "\n"`. Else a tinted block: two passes (measure the widest row, then draw)
  over rows from `wrapPiece(l, min(width() -| 4, 100))`: `{live on user tint}▌{strong bold on user tint}  {fit.row(p, w)}`
  + padding to `widest + 2` (spaces, or `\x1b[{pad}X`) + reset + `\n`.
- `raw(s)`: `begin(); above = s.len == 0 ? .blank : .row; put(s); reset; "\n"; flush()`.
- `note`/`noteAs(short, ...)`: `begin()`; interactive `sep(.row)`, oneshot `put(muted())`; format; `putLines(text, .quiet,
  null)` where text is passed through `shorten()` when `short`; reset; `\n`; flush.
- `warn`: oneshot -> `note`; else `retryOver(false); sep(.row); putLines(text, .you, "!")`.
- `err`: `summary.noteError(fmt, args)`; `begin(); retryOver(false); sep(.open)`; oneshot `put(red())`;
  `putLines(text, .bad, "✗")`; reset; `\n`; **`stash(stderr)`**; frame if zoned.
- `putLines(s, role, mark)`: per line (joined by `\n`): with colour and not oneshot: start a prose row at full width
  with a 3-space bar indent, then first line with a mark: `" {bold role}{mark}{text} "`; others `"   " + sty(mark ? .text
  : role)`; then the line. (Oneshot/no colour: the bare lines.)
- `status(end, secs, files, extra)`: `"{n} call(s) · {n} file(s)"`, ` {ok}+P{bad} −M{quiet}`, in behind view ` · {extra}`;
  time = `ledger.secs(ms)` under 9.95 s else `ledger.clock(round)`; `ruled(measure(termCols), word, role, chip = !good, ...)`
  with words `done`, `STOPPED`, `FAILED`, `OUT OF STEPS`, `OUT OF TIME`, `OUT OF TOKENS`; `retryOver(null); over = true;
  sep(.open)`; after `FAILED`: `   ↑ and Enter send it again · /model picks another model`.
- `retrying(why, no, of, ms)` / `retryOver(ok)`: closing row `{mark "!", role .you, verb "model", text why, result
  "answered on try {n}[, the reply above is dropped]" | "{n} tries failed", ms}`.
- `requestFacts`: only in `behind`: row `{verb purpose (if 1..8 bytes) else "model", text "[failed: e  ][~]{in} in[, {p}% cached]
  [  [~]{out} out][  context {p}%][  first {s:.2}s][  {n} tok/s]", ms}`.
- `runLabel`: `"{start}{n} subagent(s), {n} agent(s), {n} job(s) running · ←"`.
- `loadTheme`: file `$HOME/.local/state/omarchy/current/theme/colors.toml`, read into 8 KiB; per line `key = value`
  (value trimmed of spaces, tabs, quotes); keys `accent`, `foreground`, `red`, `green`, `yellow` with `#rrggbb` ->
  `"\x1b[38;2;{r};{g};{b}m"`; every 6-hex value is also passed to `look.theme(key, rgb)`.

### Imports and symbols used
- `sys`: `fd_t, stdout, stderr, show, writeAll, getenv, readFile, z, nowNs, termRows, termCols, isatty, open, close,
  settle, settle_at` (writes both).
- `screen`: `on, feed, cutTo, lineCount, cells, prose_mark`. `fit`: `row, add, cols, spelled, Piece`.
- `look`: `Role, Tint, on, chip, tinted, theme, question, cursorQuestion, cursor_row` (reads and resets).
- `ledger`: `Row, Part, row, measure, quote, clock, secs, firstLine, isSearch, matter`. `wrap`: `Wrap{start, feed, flush, on}`.
- `lex`: `Lang, State, langOf, skip`. `diff` (as `difft`): `draw, code, Facts{plus, minus, places, hidden, cut}`.
- `redact`: `on, scan`. `summary`: `noteError`. `agents`: `activity`. `agent`: `fmtTokens`.
- `tools` (all lazy `@import` inside functions): `running` (`on, last, shown, text(now)`), `todo_marker`, `shellJobs()`,
  `verdict.status`, `mode`, `isGuarded`, `own_at`, `said_to` (writes), `notes` (Buf; truncates it after redaction),
  `ask_tool`, `endAt`, `addEnd` (tests). `dash`: `kidRows`.
- Reverse users: agent.zig (101 uses), tools.zig (47), main.zig (34), llm.zig (17), owl.zig (10), mcp (4), fit (3),
  diff (2), agents/log/summary/wrap (1). Most-used: `note` (61), `quiet` (32), `err` (18), `oneshot`, `reply`,
  `endMessage`, `interrupted`, `diff`.
- **Essential direction: everyone -> ui; ui -> {look, ledger, fit, wrap, lex, diff, screen, redact}.** The back-edges
  `ui -> tools`, `ui -> agents.activity`, `ui -> agent.fmtTokens`, `ui -> dash.kidRows`, `ui -> summary.noteError`,
  `fit -> ui.invisible`, `diff -> ui.rowEnd/cellsOf` are incidental: pass the needed values in (a `ToolFacts` struct per
  call: verdict status, said_to, own_at, notes, running preview, mode, guarded) and move `invisible/cellsOf/clipCells/
  rowEnd/plainText` into a leaf `text` module.

### OS / env / protocols
- syscalls: `write` to fds 1/2, `statx` (theme mtime), file read (theme), `isatty` (ioctl), time. Tests: open/unlink.
- env: `HOME`, `TMUX`, `XTERM_VERSION`, `TERM`. (`AWL_VIEW`, `AWL_THINK_VIEW`, `AWL_THINK_ROWS`, `NO_COLOR` are read in
  main.zig and stored into `ui.view/think_view/think_rows/no_color`.)
- terminal protocol out: SGR incl. 24-bit `38;2`, `\x1b[4m`/`24m`, cursor up/forward (`A`, `C`), `\r`, EL `K`, ED `J`,
  ECH `X`, DECAWM `?7l/h`, cursor `?25l/h`, synchronized output `?2026h/l`, OSC 8 hyperlinks, OSC 52 clipboard, the
  private prose mark `\x1b[=p` (full-screen only), colour and cursor-position queries from look.zig.
- No external programs, no JSON.

### Zig techniques needing thought
- `comptime f: []const u8, a: anytype` printf wrappers (`print`, `note`, `noteAs`, `warn`, `err`, `flash`): 61 + 18 + 4
  call sites across the program pass Zig format strings. In Blood take a ready `str` (callers interpolate). Float
  formats used here: `{d:.2}` (`first 0.42s`), elsewhere `{d:.1}`/`{d:.0}`.
- `inline for` over a tuple of `(pointer, literal)` in `loadTheme`; anonymous struct global `th`; anonymous-struct
  parameter (`requestFacts`); tuple-typed `switch` results (`checklist`); `std.meta.eql` on `[2]usize`; `@tagName(View)`
  (lower-case tag names are user-visible: `compact`, `normal`, `detailed`, `peek`, `full`, `off`); `std.meta.stringToEnum`
  (in tui/main); `@call(.auto, f, args)` + `anytype` in the test helper `render` (write per-case test helpers instead).
- Byte-state machines with carried partial UTF-8 (`held_c2`, `think_c2`, `raw_c2`, `out_cp`): must stay byte-oriented.
- Pointer identity: `t.ptr == s.ptr` in `askWords` (first row detection: use a bool), `says[...].ptr` in `askBlock`
  (last element: use the index).
- Slices into live buffers kept across calls: `draft`, `held`, `cwd`, `Question.text/why/hint/once/wider`, `Change.path`,
  `sel_hint` (into `sel_b`): make them owned copies.
- 1 GiB virtual buffers (`change_rows`, `ask_rows`), 4-8 MiB others: plain growable `Bytes`; but keep the **caps as
  behaviour** where the code tests them: `thoughts.len == thoughts.cap` (4 MiB message), `pending.len > pending.cap/2`
  (4 MiB: frame at 2 MiB), `kept.cap` (4 MiB ring), `cbuf.cap` (64 KiB code line), `b.len == b.cap` in `askMake`,
  `Held.half` (512 KiB). Zig's `Buf.add` silently truncates at cap; add a tiny `CapBuf { bytes, cap }` wrapper.
- `std` pieces: `fmt.{bufPrint, parseInt(u24, 16), parseInt(u64, 10)}`; `mem.{eql, startsWith, endsWith, indexOf, indexOfPos,
  indexOfScalar, indexOfScalarPos, lastIndexOf, lastIndexOfScalar, indexOfAny, indexOfNone, indexOfNonePos, indexOfDiff,
  allEqual, count, trim, trimStart, trimEnd, splitScalar (with `.peek()` and iterator copy), tokenizeAny, copyForwards}`;
  `ascii.isAlphanumeric`; `unicode.{utf8ByteSequenceLength, utf8Decode, utf8ValidateSlice}`; `math.{clamp, divCeil,
  maxInt}`; `base64.standard.Encoder.encode` (Blood: `std.enc` exists, UNVERIFIED API); `time.ns_per_ms/_s`;
  `os.linux.statx`.

### Tests (23)
printThought C2 run; Gist sentences; thoughtRows layout; liveUp/keepScrolledOff; clipCells; plainText; writeSafe (temp
file `/tmp/awl-ui-{pid}.txt`); Held; putSafe; NO_COLOR; 5 markdown tests (reply, table alignment, wrapping, links/rules/
tasks, wide table/records); call rows; change rows + redaction + compact; question shows the unmasked new text; copy
(`lastCodeBlock`, OSC 52 `"\x1b]52;c;aGk=\x07"`); shorten; askRows (7 cases); long notes whole; trackCol. They all run
through `capture` (a `*Buf`) + `stripSgr`; the Blood port needs the same capture switch.

### Strings the suites grep that come from ui
`% cached`, `(no output)`, `Ctrl-O shows more`, `NEEDS YOU`, `RETRYING`, `Run this command line?`, `Run this script of`,
`STOPPED`, `WORKING`, `answered on try`, `behind the scenes`, `blank lines]`, `spaces]`, `end of the thoughts`, `failed:`,
`in the background`, `in the background, still running`, `now as job`, `interrupted`, `long line`, `more line`, `more row`,
`not run`, `not shown`, `rows: scroll up`, `running · ←`, `thinking`, `thought`, `too small`, `you ran`, `· Ctrl-T`,
`request`/`requests`, `subagent`. tui.py also detects a question by the bytes `" Esc \x1b"` (the `Esc` key cap followed
by an SGR), and reconstructs the screen with its own terminal emulator, so cursor movement sequences must be exact.

### Size / risk
~2800 lines of Blood. **Highest risk in the cluster** (and probably in the program): `frameNow`/`region`/`liveUp`
(cursor arithmetic against a real terminal), the `said` buffer + `settleSaid`, `toolOutput`'s branches, `askMake` forms,
and the streaming markdown machine. All are covered by unit tests that port 1:1, plus tui.py.

---------------------------------------------------------------------------------------------------
## 4. `tui.zig` (3357 lines) — the interactive prompt and the turn driver

### Purpose
The interactive front end: raw-mode terminal handling, the line editor (`Editor`: multi-line input, history, Ctrl-R
search, completion, pickers, `$EDITOR`, bracketed paste, type-ahead), the read-eval loop (`repl`), slash commands, `!`
shell commands, `@file` attachments, the turn driver (`runAgent`) with the key **pump** that runs while the model works
(draft, queue, Shift-Tab, Ctrl-O/T, `←` agents view over a running turn), the approval-question key loop (`askUser`),
full-screen mode glue (`enterFull`/`leaveFull`/`fullDraw`), the status line (`footer`), `/help`, the welcome banner and
owl animation glue, desktop notifications, and piped-stdin mode (`plain`).

### File-level state (45 vars) -> one `Tui` struct
Terminal: `orig: termios`, `have_orig`, `title_on` (AWL_TITLE != "off"), `start_full` (pub).
Wake: `wake_note: Buf(tools.out_cap + 4096)`.
Welcome: `play: ?Play{t0, was, under: ui.RowLog, low}`, const `owl_ns = 40 ms`.
Status: `status_items = "model,mode,branch,net,agents,ctx"` (overridden by `AWL_STATUS` at each prompt), `branch_b[128]`,
`branch`.
Type-ahead: `paste: Paste{m, cr, b[8]}`, `replay[256]`/`replay_n`, `draft_mem: *[4 MiB]u8`/`draft_n`,
`q_mem: *[4 MiB]u8`/`q_n`/`q_count`, `esc: enum{none,esc,seq}`, `ta_seq[16]`/`seq_n`, `ta_paste`, `ta_rest: []const u8`,
`hist: ?*Buf`, `cmd_mem[1024]`/`cmd_n`/`cmd_out[1024]`.
Agents view over a turn: `want_dash`, `dash_busy`, `asking`, `dash_closed_at`, `esc_at`.
Rewind: `esc_armed: u64`.
Background agents seen from the prompt: `agent_sum: agents.Summary`, `jobs_seen`, `watch_until`, `last_poll`, `modal`,
`kids_at`.
Editor: `editor: ?*Editor`, `text_mem: *[4 MiB]u8`, `in_mem[4096]`.
Key log: `keylog_path: ?[]const u8` (pub; AWL_DEBUG_KEYS), `keylog_fd`, `keylog_t0`, `keylog_buf: Buf(1<<16)`.
Constants: `mouse_on = "\x1b[?1000h\x1b[?1002h\x1b[?1006h"`, `mouse_off` (same with `l`), `input_cap = 4<<20`,
`quiet_ns = 1 s`, `burst_ms = 8`, `paste_hint`, `prompt = " › "`, `indent = "   "`, `max_items = 4096`,
`commands` (26 `Cmd{name, arg, desc}`), `help_keys` (16), `help_marks` (11).

### Public API
- `pub fn repl() u8` — the interactive loop; returns the exit code (0). Falls back to `plain()` when stdin or stdout is
  not a tty.
- `pub fn restore() void` — put the terminal back (also on panic and from the quit-signal handler).
- `pub fn bigBuffersLazy() void` — mmap the three 4 MiB input buffers (NORESERVE, MADV_NOHUGEPAGE); called first in main.
  In Blood: plain growable `Bytes` with a 4 MiB cap check; the function becomes a no-op.
- `pub var start_full: bool` (`--full` / `AWL_FULL=1`), `pub var keylog_path: ?[]const u8`.

### `repl()` sequence (exact order matters for what the test PTY sees)
1. Not a tty pair -> `return plain()`.
2. `ioctl(0, TCGETS, &orig)`; `defer restore()`; `sys.catchQuit(&restore)`; `selcopy.start()`;
   `sys.event_fd = selcopy.pollFd(); sys.event = &selected`.
3. `title_on`; if on write `"\x1b[22;2t"` (push the terminal title).
4. `setMode(false)` (raw, ISIG off) — writes `"\x1b[?2004h"` (bracketed paste) every time it is called.
5. `ui.askColors()`; `enterFull()` if `start_full`; `welcome()`; skill load notes; `ui.gap()`; `ui.row_log = null`;
   `recap()` if resumed; write `"\x1b[?1004h"` (focus reports); `sys.watchResize(&resized)`.
6. Create the `Editor`; `ui.prompt_rows = &busyRows`; `ui.step_aside = &stepAside`; `session.loadHistory(&ed.hist)`.
7. Loop: `setMode(false)`; if the agents view is still up from the turn -> `ed.resumeDash()`; `line = held command or
   ed.read()` (null -> return 0); `setMode(true)` (ISIG on: Ctrl-C becomes SIGINT on the signalfd during a turn);
   - `wake_note` non-empty (background work finished at an empty prompt): `agent.withhold(&wake_note)`, show it with
     `ui.background`, `agent.wake(note)`, `runAgent`, continue.
   - trim; empty -> continue; `/x` -> `command(text)`: `true` quit, `false` handled, `null` not a built-in.
   - `promptCommand(text, &expanded)` (saved prompts / `/skill:name`): text becomes the expansion, `from_file = true`.
   - else `/word` that `looksLikeCommand`: one of the notes
     `unknown command {w} · the skill runs as /skill:{name}` / `unknown command {w} · did you mean {c}? (/help lists them all)` /
     `unknown command {w} (/help lists them; a leading space sends the line as text)`.
   - one-line `!cmd` (not from a file) -> `shell(cmd)`.
   - else `msg = text` (+ `attach()` unless from a file), `agent.user(msg)`, `runAgent(&ed)`.

### Terminal modes and sequences
`setMode(signals)`: from `orig`: `ECHO=0, ICANON=0, ISIG=signals, IEXTEN=0, IXON=0, ICRNL=0, VMIN=1, VTIME=0, VQUIT=0`
(no SIGQUIT), `ioctl(0, TCSETS, &t)`, then `"\x1b[?2004h"`.
`restore()`: `dash.close()` if on; `leaveFull()`; `selcopy.stop()`; drain pending colour-query answers
(`while look.waiting and wait(stdin, 100)` read keys); `sys.event = null`; `ioctl(0, TCSETSW, &orig)`;
write `"\x1b[?2004l\x1b[?1004l\x1b[?25h\x1b[0m"`; if `title_on` `"\x1b[23;2t"`.
`readKeys(b)`: `read(0)`; `look.take(b, n)` strips terminal replies (colour answers, cursor reports) and returns the
remaining length; if nothing remains returns 1 with `b[0] = 0` (so "0 bytes" still means EOF only).
`setTitle(mark)`: `"\x1b]2;{mark}{space if mark}{folder name, sanitized} · awl\x07"`; marks `⋯` working, `?` waiting, `""`.
Sanitizing drops C0/DEL, C1 (C2 80..9F), U+202A..202E, U+2066..2069, and stray bytes >= 0x80.
`enterFull()`: `"\x1b[?1049h" + mouse_on + "\x1b[H\x1b[2J"`; `screen.on = true; ui.redraw = &fullDraw`.
`leaveFull()`: `screen.on = false; ui.redraw = null`; `mouse_off + "\x1b[?25h\x1b[?1049l"`; write `screen.all()` (+ `\r\n`
if it does not end in a newline); `screen.reset()`.
`out(s)`: `ui.sceneEnd()` then `writeAll(stdout)`.

### The editor (`Editor` struct, tui:2505-3357)
Fields: `text` (4 MiB), `dropped`, `len`, `cur`, `row` (terminal row of the cursor relative to the prompt top), `hist: Buf(4 MiB)`
(entries separated by NUL), `hpos: ?usize`, `pasting`, `last_cr`, `ctrl_c`, `in: *[4096]u8` + `in_n`/`in_i` (raw input
buffer, also read by the pickers and the dashboard), `preset` (type-ahead left over), `search_q[256]`, `search_n: ?usize`,
`search_pos`, `foot`, `up` (prompt is drawn), `pad`, `drawn_w`, `above:[256]u16` (cells of each drawn row above the
cursor), `at_col`.
- `byte() ?u8`: refill when empty. Inline mode: wait on stdin with a timeout chosen as: owl frame due -> its ms;
  `wakeable()` -> 500; not modal and (`watching()` or a selection hint showing) -> 1000; `selcopy.busy()` -> 1000; else -1
  (forever). On timeout: owl tick; `woken()` -> return null; `selcopy.expire()`; unless modal: `aside(); pollAgents();
  render()`. Full-screen: 250 ms waits with resize/agent polling and `fullDraw()`. `http.wait` error (signal) -> returns
  `3` (Ctrl-C). `readKeys` 0 -> null (EOF). Every chunk goes to `keylog`.
- `wakeable()`: `len == 0 and !modal and !pasting and tools.jobsRunning() > 0`; `woken()`: `tools.reapJobs(&wake_note,
  false)` and whether it produced a note.
- `burst()`: more input right behind the byte just read (8 ms poll, or the rest of the buffer not starting with ESC unless
  it is the paste-end marker) -> the Enter/Tab was pasted, not pressed. `peekSoon()`: next byte if buffered or within 30 ms.
- `read() ?[]const u8`: reset (`len = cur = preset`), `ui.themeTick()`, `branch = gitBranch()`, `AWL_STATUS`,
  `pollAgents()`, `setTitle(waiting ? "?" : "")`, `render()`, start the owl animation if it fits. Key table:

| byte | action |
|---|---|
| (pasting) | every byte through `paste.feed` (insert text / end paste); a lone Ctrl-C chunk still acts as a key |
| `\r` | burst -> insert `\n`; else submit: `cur = len; leave()`; push to history (+ `session.appendHistory`) if non-blank; return text |
| `\n` (Ctrl-J) | insert `\n` (unless it follows a pasted `\r`) |
| 3 Ctrl-C | clears a non-empty line; at an empty line first press prints `Ctrl-C again to quit`, second returns null |
| 4 Ctrl-D | empty -> quit (null); else delete forward |
| 1 / 5 | line start / line end |
| 21 Ctrl-U, 11 Ctrl-K, 23 Ctrl-W | kill to line start / to line end / word back |
| 18 Ctrl-R | history search (`search()`), repeated presses go older; bell `\x07` when none |
| 7 Ctrl-G | `externalEditor()` |
| 20 Ctrl-T | toggle checklist: notes `tasks shown while the model works (none yet)` / `tasks hidden · Ctrl-T shows them` |
| 22 Ctrl-V | clipboard image -> insert its `[image N]` marker + space |
| 16 Ctrl-P | `cycleModel()` (next in `AWL_MODELS`, else model picker) |
| `\t` | burst -> insert tab; else `complete()` |
| 15 Ctrl-O | `ui.cycleView()` |
| 12 Ctrl-L | `"\x1b[H\x1b[2J"`; `up = false; ui.floor = 0; ui.above = .blank` |
| 127 / 8 | delete the character before the cursor |
| 27 | `escape()` |
| >= 32 | insert, taking the rest of the UTF-8 sequence in one go |
  After each key, `render()` only when the input buffer is drained (batches pastes).
- `escape()`: `peekSoon()` none -> `loneEsc()` (at an empty prompt: arm rewind for 2 s — the status line shows
  `esc again to rewind`; second Esc -> `rewind()`). `\r` after ESC -> insert `\n` (Alt-Enter). CSI/SS3 body collected to its
  final byte: `scrollKey` (PgUp/PgDn/End/mouse in full-screen), `200~` paste start, `D` (left: at an empty prompt opens the
  dashboard), `C`, `H`/`1~`, `F`/`4~`, `3~` delete, `I`/`O` focus in/out -> `agents.setFocused`, `Z` Shift-Tab ->
  `cycleMode()`, `A`/`B` history older/newer.
- `layout(w, lo, hi, b) Layout{rows, cur_row, cur_col}`: walks the text as the terminal wraps it: first row starts after
  the 3-column prompt, continuation rows are indented 3; word wrap (a word that fits a row is not split: `wordCols`), a
  space at the right edge is swallowed, tab drawn as one space, wide chars 2 cells; rows in `[lo, hi)` are written to `b`
  joined by `"\r\n" + indent`. Called twice per render (measure, then draw a window around the cursor).
- `render()`: full-screen -> `fullDraw()`. Inline: `max_rows = max(termRows -| (3 + foot), 3)`; if taller, a window ending
  at the cursor row with a header `"{muted}  ↑ {lo} more lines · Ctrl-G shows all{plain}\r\n"`; erase the previous drawing
  (`ui.clearUp(&b, upNow())`) or take the live area down; `pad` blank rows so the prompt does not jump up after a turn
  (`pad = max(above != blank, ui.floor -| drawn)`, limited to the room); rows; record `above[]` cell widths; footer row
  `"\r\n\x1b[K" + footer`; park the cursor (`\x1b[{n}A`, `\r`, `\x1b[{col}C`); `ui.floor = last + 1`; one write.
  `upNow()`: rows from the prompt top to the cursor **as the terminal has rewrapped them** after a narrowing resize.
- `aside()`: erase the prompt so something can print in its place (no-op in full-screen). `leave()`: aside + `ui.userEcho(text)`.
- `history(dir)`, `search()`: walk NUL-terminated entries in `hist`. `histPush(h, t)`: append + NUL; an entry that does
  not fit whole is dropped entirely.
- `complete()`: word before the cursor; `/x` at the line start -> `completeCommand`; not `@...` -> insert a tab. `@dir/base`:
  list the directory with `getdents64` (hidden names only when the base starts with `.`; max 256 names / 4096 bytes);
  no match or unreadable -> `filePicker` else bell; one match -> complete + `/` (directory) or space; a longer common prefix
  -> insert it; several -> `filePicker`, else a note listing up to 40 names (`… {n} more`).
- `filePicker(s, typed)`: `tools.listFiles(&o)` (the project's files, via `fd`; false when unavailable), up to 4096 items,
  `pick("attach a file", items, typed, {paths: true})`; the choice replaces the word: `@path `.
- `completeCommand(word)`: built-in commands then prompt commands (`prompts.list`), labels `"{name:<12} {desc}"`; a single
  prefix match completes directly, else `pick("commands", labels, word, {match: names})`; a space is appended when the
  command takes an argument (all prompt commands do).
- `rewind()` (Esc Esc, `/rewind`): pick a user message (`"rewind to before this prompt"`, newest first, first one tagged
  `  (last)`); if files changed since (`undo.newest() >= turn`), pick between
  `conversation and files: put back the files changed since` / `conversation only: files stay as they are now`;
  retitle the old session `"{title} (before rewind)"`; `agent.restartSessionAt(i); agent.rewind(i); ui.clearPlan()`;
  `tools.undoFrom(turn, &o)` -> note `{list}put back {n} file{s}`, or a pending note for the model; note
  `rewound · the conversation before it is kept in ← as “{title} (before rewind)”`; the prompt text goes back into the editor.
- `externalEditor()`: write the text to `sandbox.scratch("prompt.md")` (O_EXCL|O_NOFOLLOW, 0600), restore the terminal
  (`"\x1b[?2004l\x1b[?1004l"`, mouse off, `TCSETSW orig`), `fork`; child: `sys.unblockAll()`,
  `execve("/bin/sh", ["/bin/sh","-c","exec ${VISUAL:-${EDITOR:-vi}} \"$1\"","sh",path], childEnvp)`, `exit(127)`; parent
  `wait4`; re-enter raw mode; non-zero exit -> note `the editor exited with {d}; the prompt is unchanged`; else read the
  file back (trailing newlines/spaces trimmed); unlink.
- `dashboard()` / `resumeDash()`: run the agents view (`dash.run(&dashKey)` / `dash.loop`), then open the chosen session.
- `pasteEnd()`: note `input limit reached: {d} KB of the paste were not added (limit {d} MB)` when bytes were dropped.

### `Paste` (bracketed paste filter) — security-relevant
`feed(c) ?[]const u8`: matches the end marker `"\x1b[201~"` incrementally (it may be split across reads); returns null when
the paste ended; otherwise the text to add: a false marker start is re-emitted **without its ESC**; `\r` -> `\n`; `\n` right
after `\r` dropped; tab and bytes >= 32 except 127 kept; all other control bytes dropped. Test:
`"a\rb\r\nc\n\td\x03\x04\x7f\x1b[A\x1b\x1b[20x\x1b[201"` -> `"a\nb\nc\n\td[A[20x"`, then `~` ends it.

### The pump: keys while a turn runs
`runAgent(ed)`: `agents.set(.running)`; `setTitle("⋯")`; `tools.ask = &askUser`; `sys.tick = &pump`;
`sys.key_fd = stdin`; `agent.steer = &takeQueued`; `ui.startTurn()`; loop `o = agent.run(); secs += agent.run_secs; pump();`
while `o == .done` and messages are queued (each is echoed and sent as the next user message). Desktop notification if the
terminal is unfocused, not cancelled and `secs >= agents.notifyMinSecs()`. Afterwards: queued text + draft return to the
editor (`ed.preset`), unconsumed keys (`replay`) and a half-read escape sequence are replayed into `ed.in`, an unfinished
paste carries over (`ed.pasting`, unless cancelled), state reset; `defer`s: `ui.endTurn()`, `agents.set(.idle)`,
`tools.ask = null`, `sys.tick = null; sys.key_fd = -1; sys.settle_at = 0; agent.steer = null; ui.draft = ""; ui.queued = 0;
ui.held = ""; dash.clearKids()`.
`pump()` (called ~every 200 ms by waits via `sys.maybeTick`, and at once on a key via `sys.keyTick`): `pollKids()` (1 Hz ->
`dash.pollKids`); if the agents view is up -> `busyDash()`; non-blocking `poll(stdin, 0)` + `readKeys` loop -> `feedKeys`;
EOF -> `sys.key_fd = -1`; **a lone Esc** (state `.esc` and nothing more arrived this tick) -> `kill(getpid(), SIGINT)`
(interrupt like Ctrl-C) unless it came within 350 ms of the view closing; publish `ui.draft`, `ui.queued`;
`selcopy.expire()`; `ui.tick()`.
`key(c)` (type-ahead): paste mode -> `addDraft(paste.feed(c))`. ESC state machine: after ESC, `[`/`O` start a sequence,
`\r` = Alt-Enter (newline in the draft). Sequences: `I`/`O` focus; `200~`/`201~` paste; `Z` -> `cycleMode()`; scroll keys
and mouse (`<...`) handled/dropped; `D` with an empty draft (not while asking) -> `want_dash`; everything else is saved in
`replay` for the editor. Plain bytes: `\r` -> in a burst a newline, else `queueDraft()`; `\t` -> burst: tab, else replayed;
`\n`; 127/8 delete a char; 21 clear; 20 `ui.togglePlan()`; 15 `ui.cycleView()`; 22 paste image; printable/UTF-8 -> draft.
`queueDraft()`: a one-line `/cmd` or `!cmd` (<= 1024 bytes) becomes the **held command** (`ui.held`; runs when the turn
ends via `heldCommand()`, which echoes it and adds it to the history); other text is appended to the queue (`\n\n` between
messages), `q_count += 1`. `takeQueued()` (also `agent.steer`: the agent takes queued text before its next step) returns
the queue and records it in the history.
`busyRows(b, w) usize` (`ui.prompt_rows`): the prompt (`" › "`, quiet while a question is up) + the tail of the draft
that fits `w -| 4` columns (newlines/tabs as spaces) + `\n` + `footer` when the status line is on; returns the cursor column.
Agents view over a turn: `openBusyDash(rest)` (`setMode(false)`, `ui.hold(true)`, `modal = true`, `dash.busy = true`,
`dash.open()`), `busyDash()` (drain keys with `dashKey(0)` into `dash.feed`, then `dash.tick()`), `closeBusyDash()`
(`dash.close()`, `setMode(true)`, `ui.hold(false)`, poll agents quietly, redraw).

### `askUser() tools.Answer` (approval key loop; safety-critical — keep every rule)
- If the agents view was up it is closed first and a note is shown:
  `the agents view closed: this session needs an answer · keys paused, press y/n when ready`; keys are then **dropped until
  one full second passes with none** (`quiet_until`, re-armed by every key).
- Offers: `once = [y "yes", n "no"/"no, go on without it", Esc "stop"/"stop the task"]`; `wider`: `p` =
  ``allow every `{prefix}` command in this session`` (when `tools.sessionPrefix(ask_command)` is <= 40 plain-ASCII bytes
  and this is not an ask-once), `a` = `allow everything from now on (Auto mode)` / long form
  `allow every command and change from now on without asking (Auto mode)` (when not ask-once and (prefix or mode is
  ask/edits)).
- Loop: on first pass and on every window size change (inline: wait for the resize to settle up to 300 ms, ask the cursor
  position, drop keys) -> `screen.toEnd(); ui.ask(question); pump() (or drop keys); ui.askKeys()`.
- One desktop notification per question (`agents.desktop("awl asks", "allow? {line}")`): at once when unfocused, else
  after 30 s when focus is unknown.
- `poll([stdin, sigfd, winch_fd], 250 ms full-screen / 1000 ms)`: timeout -> `ui.tick()`; signal -> `.cancel`; resize -> loop.
- Read: EOF -> `.cancel`. A lone ESC with nothing behind it within 30 ms -> `.cancel`. **Only a single byte read on its
  own answers**: `n > 1`, an ESC, an open paste or escape state means type-ahead: bytes go to the draft via `key()` with
  `ta_rest = " "` (so no Enter in it sends) and the hint `text kept for the prompt · answer with one key` is shown.
- The key must be offered at the *current* window size (`ui.offers(lower(b))`), then: `s` -> `ui.askWhole()` and redraw;
  `y` -> `.yes`; `n` -> `.no`; `p` -> `tools.allowPrefix(pre)`, note `` `{pre}` runs without asking from now on ``, `.yes`;
  `a` -> note `mode is now Auto: nothing in the project asks from here on` (if mode was ask/edits), `.always`.
- `defer ui.answered()`, title `?` during, `⋯` after.

### Pickers
`pick(title, items, query, opts{start, paths, match}) ?usize`: modal list drawn at the cursor (full-screen: at the foot,
`"\x1b[{row};1H\x1b[J\x1b[?25h"`), filtered as you type by `score(s, q)` (4 basename prefix, 3 basename contains, 2 path
contains, 1 letters in order, 0 none; case-insensitive; with `paths` ties sorted by shorter path), 10 visible rows
(`min(10, max(termRows -| 4, 1))`). Header `"{title} · {n} of {total} · ↑↓ Enter · Esc[ · {k} more below]"` (the keys part
dropped when too narrow) muted; query line `"{accent}› {plain}{query}"`; rows `"▸ "` accent (selected) or two spaces muted;
`  no match`. Keys: Enter (not in a burst) pick; Ctrl-C/Ctrl-G/Esc cancel; Tab/Ctrl-N/↓ next; Ctrl-P/↑/Shift-Tab previous;
PgUp/PgDn by a page; Backspace; Ctrl-U; pasted text only filters. Erases itself (`\x1b[{n}A\r\x1b[J`) before returning.
Uses `[4096]u16` + `[4096]u3` stack arrays and `std.sort.pdq`.
`resumePicker(l)`: rows `"{age:<11} {prompt}[  (this one)]"`, title `resume a conversation from this folder`.
`modelPicker()`: `llm.models(cfg, &ids, &infos[1024])`; rows `"{id}[  {ctx/1000}k][  (current)]"`, title `switch model`;
errors `could not list models at {host}`; `model: {m} (the only one the server lists; /model NAME sets another)`.
`switchModel(id, ctx, vision)` -> note `model: {id}`. `cycleModel()`: `AWL_MODELS` comma list, next after the current.

### Slash commands (`command(text) ?bool`; null = not a command, true = quit)
`/quit` `/exit`; `/clear` `/new` (note `new conversation`); `/resume [N]` (picker when interactive; list rows
`"{k:>2}  {age:<10}  {prompt}[  (this one)]"` + `/resume N to open one`; `no saved sessions for this folder`;
`no session {arg}; /resume lists them`); `/copy` and `/copy code` (`nothing to copy yet`, `no code block in the last reply`,
then `copied {n} line{s} to the clipboard`); `/undo` (`nothing to undo...`; adds a pending note for the model);
`/mode [NAME]` (`mode: {name} · Shift-Tab cycles it` + list `modes (/mode NAME; Shift-Tab cycles all but Full access):` +
`"\n  {name} ({tag}): {desc}"` per mode; `unknown mode: {arg}`); `/network [on|off]`, `/online`, `/offline`
(`networkCommand`, 7 distinct notes incl. `AWL_NETWORK=off: commands cannot use the network in this session, and nobody can approve it`);
`/model [NAME]`; `/advisor [..]`; `/compact` (`nothing to compact yet`); `/usage` (`agent.usagePanel` + `bgUsage`);
`/context` (`context: {k:.1}k[ of {lim}k ({pct}%)] · {n} messages · system prompt + tools {kb:.1} KB · mode {name}[ · profile {p}]`
+ reports + `\nchanged: a, b` + `\nread: a, b`); `/diff`; `/rewind`; `/agy [model [NAME]]`; `/quota [24h|7d|30d|doctor]`;
`/mcp`; `/agents`; `/bg TASK` (`◆ background agent started · ← to watch it`, usage note, skill check, error
`could not start a background agent`); `/full` (toggle; note
`full screen · PgUp/PgDn or the wheel scroll · drag copies, Shift-drag selects · /full again to leave`); `/expand [N]`;
`/think [off|peek|full|last]`; `/view [compact|normal|detailed|behind]` (`view {name}, from here on`); `/theme`
(`theme reloaded`); `/help`.
Argument slicing is by fixed offsets (`text[7..]`, `text[5..]`...) after a `startsWith("/cmd ")` check — keep the trims.
`userMode(m)`: `tools.setMode(m, "user")`, sets `agent.mode_note` to one of five fixed bracketed sentences (tui:1714-1718),
note `mode: {name}`. `cycleMode()`: ask -> edits -> auto -> plan -> ask; full -> ask.
`showDiff()` (`/diff`): scratch file `sandbox.scratch("diff.txt")` opened O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW 0600 **without
CLOEXEC**; runs via `tools.ownGit` the shell line
`{ git rev-parse --git-dir >/dev/null || exit 0; git --no-pager diff --ignore-submodules=all HEAD 2>/dev/null || git --no-pager diff --ignore-submodules=all; git ls-files --others --exclude-standard -z | xargs -0 -r -n1 git --no-pager diff --no-index -- /dev/null; } >&{fd} 2>&1`;
reads it back (up to 64 MiB), unlinks; notes `no changes`, `/diff: {awl: ...}`,
`no git repository here: /diff has nothing to compare with`, `fatal:...` (first 200 bytes); colours each line by
`diffKind` (file bold, meta muted, hunk: `@@ .. @@` accent + rest muted, add green, del red) through `shownLine` (control
bytes as `^X`, C1 as `^?`); final note `{n} file{s} changed · +{a} -{r}`.
`shell(cmd)` (`!cmd`): `ui.startTurn(); sys.tick = &ui.tick; ui.userTool(c); tools.userShell(cmdZ, &o)`;
`agent.withhold(&o)`; `ui.toolOutput(o, ok, ms)`; appends to `agent.pending_note`:
``[The user ran `{cmd}` in the shell:\n{output up to 16 KiB}\n]``.
`attach(text, &msg)`: for each `@word` (trailing `.,;:!?)"'` trimmed; max 16): hidden by `AWL_SANDBOX_HIDE` -> note
`@{w}: hidden by AWL_SANDBOX_HIDE; not attached`; image extension (`.png .jpg .jpeg .webp .gif`, case-insensitive) ->
`holdImage` and `"\n\n{marker} is {w}"`; a text file under 32 KiB without NUL ->
`"\n\n<file path=\"{w}\">\n{body}{\n if missing}</file>"` (after `agent.withhold`), `tools.files_read.note(w)`, note
`attached {w} ({n} lines)`; too large/binary -> note `@{w}: too large or binary to attach; the model can read it`.
`holdImage`: notes `{what} is not a PNG, JPEG, WebP or GIF image`, `{what} is over {d} MB: too large to send`,
`at most {d} images per message`, `{what} attached as {marker} ({kb} KB); the model needs vision to see it`.
`promptCommand(text, dst)`: `prompts.expandLine(root, text, dst, &desc)`; errors -> note
`/{name}: {no such skill | SKILL.md is 1 MiB or more; not sent | cannot read its SKILL.md} (/help lists the skills)`; success
-> note `/{name} · {description} · {n} lines · /expand shows the prompt` (for `/init`:
`update AGENTS.md (it exists)` / `write AGENTS.md (creates it)`), and the prompt is kept for `/expand`.
`nearCommand(word)`: prefix match, else Levenshtein distance < 3 and `d*2 < name.len` (single-row DP, `[17]usize`).
`looksLikeCommand(text)`: `/` + 1..32 chars of `[A-Za-z0-9_-]` up to the first space.

### Status line `footer(b, w)`
`indent`, then either `{live}esc again to rewind{plain}` (when armed) or the items of `status_items` (comma list; default
`model,mode,branch,net,agents,ctx`; also available: `think`, `view`, `dir`, `session`, `tokens`), separated by
`"{quiet} · "`, each dropped when it does not fit: `model` (cut to 32 cols), `mode` (coloured by mode), `branch`
(`⎇ {branch}`), `net` (`network on`, `.you`), `agents` (`? {n} need(s) you[ · ◆ {m} running] · ←` in `.you`, or
`ui.runLabel("◆ ", 0, running)` in `.live` when not busy), `ctx` (`context {pct}% of {lim}k`, `.bad` >= 80 %, `.you` >= 60 %;
`context {k:.1}k, limit unknown`); a `ctx` that is last is right-aligned to column `min(w, termRows > 8 ? 103 : 40)`.
A selection hint (`ui.sel_hint`, e.g. `copied 3 lines`, `view compact`) is shown first while `now < ui.sel_until`.
`gitBranch()`: reads `{root}/.git/HEAD` (or follows a `gitdir: ` file for worktrees/submodules): `ref: refs/heads/X` -> X,
else the first 7 bytes.

### Welcome and recap
`welcome()`: `AWL_WELCOME=off` -> one raw line `awl · {model} · /help`. Else (fresh start and `owl.fits`): the owl (printed
statically in full-screen/NO_COLOR, else `owl.h` blank rows that the animation paints into, with `ui.row_log` recording
the rows printed under it), then `"{ind}{accent}\x1b[1mawl{plain} {version} · [coding agent · ]{model}"`, then
`{ind}/resume 1 continues “{prompt}…” ({age})` or `{ind}/help for commands[ · Shift-Tab changes mode]`, `AGENTS.md loaded`,
`repo {…} off (untrusted)`, sandbox notes (`no docker CLI: ...`, `no bwrap: the model's commands are refused (install bubblewrap, or AWL_SANDBOX=off)`,
`no sandbox: commands run unconfined`, `the model's commands, write and edit do not run here: {why}`), and the
`AWL_SANDBOX_HIDE` notes. `version` is `@import("main.zig").version` (tests read it from `build.zig.zon`).
Owl animation: `Play.up()` computes how many rows above the cursor the owl is (owl height + rows under it as the terminal
wraps them now + the prompt); `owlTick()` every 40 ms (skipped while the tty output queue is not empty: `ioctl(1, TIOCOUTQ)`),
`owlPaint(t)`, `owlEnd()` (registered as `ui.scene`, so any output ends the animation first).
`recap()`: after a resume, `agent.lastExchange` -> echo the last prompt (first 10 lines, `  … {n} more lines`) and
re-render the last reply.
`openSession(p)`: refuses a session in use (`that session is in use by {a background agent|awl in another terminal} (pid {d}); ← shows it`,
or `session.busyNote`), then `agent.clear(); tools.endPrefixes(); ui.clearPlan(); session.close(); agent.resume_(p)`
(on failure go back to the old one), notes `resumed {n} message{s} · {title}` and the `{d} call(s) had no result ...` one.

### Background agents seen from the prompt
`pollAgentsAs(quiet)`: `agents.poll(&events[8], null)` -> `agent_sum`; unless quiet, one note per event:
`? agent “{t}” needs your approval · ← to answer` (yellow), `✓ agent “{t}” finished · ← to see it` (green),
`✗ agent “{t}” {timed out|failed|ended unexpectedly}[: {why}] · ← to see it` (red), `■ agent “{t}” stopped`.
`dashWait(ms)`: `poll([stdin, sigfd, sys.eventPoll(), inotify fd])`; `dashKey(ms) dash.Key`: decodes bytes from the editor's
input buffer into `dash.Key` (arrows, Home/End, PgUp/PgDn, Del, paste start/end with every pasted byte as `.char`/`.enter`,
Esc vs Esc-sequence via `peekSoon`, focus reports, `\r` not in a burst = enter, tab, backspace, ctrl).
`selected() bool` (`sys.event` callback, copy on select through selcopy.zig): `.copy(t)` -> `ui.clipboard(t)`, hint
`copied {n} line{s}`; `.too_large` -> hint `selection too large to copy`; redraws whichever surface is up.
`notify(o, secs)`: bell `\x07` + `agents.desktop("awl finished" | "awl stopped", "“{title}” after {secs:.0}s")`.
`scrollKey(s) bool` (full-screen only): `5~`/`6~` half-page, End (`F`/`4~`) when scrolled, SGR mouse `<b;x;y` `M`/`m`:
64/65 wheel +-3, 0 press / release (release: `screen.drag`, copy the selection), 32 drag; a middle-click press (`<1;..M`)
prints `middle click pastes with Shift held (awl --full has the mouse, for the wheel and copy on select)`.
`fullDraw()`: builds the bottom rows for `screen.draw`: the live region (`ui.region(&lb, w -| 1, false, 0)`) while busy;
else the editor rows (window of `max(h/3, 3)` rows around the cursor) or the bare prompt; then the footer (not while
busy: `busyRows` already added it); up to 128 rows; cursor = editor position or the region's, hidden at a question.

### `plain()` — piped stdin
Reads stdin in 64 KiB chunks into a 16 MiB buffer; each line (trimmed) is a prompt: `/command` lines run `command()`
(`/quit` ends), other lines `agent.user(text); agent.run()`. A final line without `\n` is processed at EOF. Returns 0.

### `keylog(bytes)` — `AWL_DEBUG_KEYS=FILE`
Appends (O_APPEND, 0600) one line per input chunk: `+{ms}ms n={len} ` then bytes escaped: `\e`, `\r`, `\n`, `\\`,
printable ASCII as is, others `\x{hh}` (lower-case hex), `\n`.

### `/help` (`helpText(b, w, prompt_list, spath)`)
Sections `keys`, `marks`, `commands`, `prompt commands` (headers accent+bold, each preceded by `\n` except the first);
rows `"  " + left padded to 19 (keys/marks) or to the widest command+arg+1 + description (muted, word-wrapped with a
hanging indent)`; commands in **two columns read downwards when `w > 2 + 2*(cw+dw) + 3`** (from 100 columns); prompt
commands from `"/name\tdescription"` lines; then `your own: ~/.config/awl/prompts/NAME.md or .agents/prompts/NAME.md ($ARGUMENTS fills in)`
and `\n\n{muted}session {path with ~}`. The tables `commands` (tui:2213-2240), `help_keys` (2282-2299), `help_marks`
(2301-2313) must be copied verbatim; the test checks every description appears and no row is as wide as the terminal at
60/80/99/100/160 columns, e.g. `"  /resume [N]     open a saved conversation\n"` at 80 and `"  /init           write an AGENTS.md"`.

### Imports and symbols used
- `sys`: `stdin, stdout, fd_t, read, writeAll, show, open, close, check, isatty, getenv, nowNs, termRows, termCols, readFile,
  exists, z` + the event-loop hooks it **writes**: `tick, key_fd, settle_at, event, event_fd` and uses `catchQuit, watchResize,
  winch_fd, sigfd, drainResize, drainSignals, eventPoll, runEvent, unblockAll, childEnvp, envp, Error`.
- `http`: `wait(fd, ms) !bool` only (poll-with-hooks helper). `look`: `take, waiting`.
- `ui`: nearly the whole pub surface (see section 3) including writes to `redraw, prompt_rows, step_aside, scene, row_log,
  draft, queued, held, draft_changed, sel_hint, sel_until, floor, above, think_chosen`.
- `agent`: `cfg, resumed, n_msgs, project_agents_md, projectRoot, user, run, run_secs, Outcome, steer, withhold, wake, clear,
  resume_, lastExchange, userMessages, message, turnFrom, restartSessionAt, rewind, pending_note, mode_note, setModel,
  ctx_limit, ctx_tokens, listedVision, usagePanel, usageShort, usageReport, promptReport, token_use, systemBytes, profile,
  compactNow, fmtTokens`.
- `tools`: `ask, Answer, asking_once, ask_command, ask_text, ask_why, sessionPrefix, allowPrefix, endPrefixes, mode, Mode,
  modeName, modeDesc, parseMode, setMode, setNetwork, shellJobs, jobsRunning, reapJobs, out_cap, userShell, ownGit, listFiles,
  undoLast, undoFrom, files_read, files_changed, advisorCommand, agyInfo, agyModel`.
- `session`: `path, start_cwd, dirPath, list, Entry(.prompt/.age/.file), pathOf, loadHistory, appendHistory, restart, close,
  locked, busyNote, filled`. `agents`: `set, focus, setFocused, notifyMinSecs, desktop, askLine, titleOf, title_head, poll,
  Summary, Event, finalOf, busyElsewhere, putSidecar, userText, scan, Row, spawn`.
- `sandbox`: `missing, backend, on, net, no_net, enforce, unlockable, hiddenPaths, hideLinks, hiddenInGit, hideProblem, scratch,
  userHidden`. `image`: `clipboard, add, marker, max_bytes, max_images`. `llm`: `models, ModelInfo`. `prompts`: `list,
  expandLine`. `skills`: `notes, find, untrusted*, offText`. `selcopy`: `start, stop, pollFd, ready, done, expire, busy,
  lineCount`. `dash`: `on, busy, open, close, feed, tick, run, loop, waitFd, pollKids, clearKids, Key`. `screen`: see sec. 1.
  `fit`: `cols, row, prefix`. `owl`: `fits, print, paint, h, w, frames`. `quota`, `mcp`, `undo` (`newest`), `main` (`version`).
- **Essential direction: tui -> everything; only main.zig imports tui** (`repl`, `restore`, `start_full`, `keylog_path`,
  `bigBuffersLazy`). tui is the natural owner of the root `App` state in Blood.

### OS facilities, files, env, programs
- syscalls: `ioctl` TCGETS/TCSETS/TCSETSW/TIOCOUTQ; `poll`; `read`/`write`; `kill(getpid(), SIGINT)`; `fork`, `execve`,
  `wait4`, `exit`; `getdents64`; `open` with O_EXCL/O_NOFOLLOW/O_APPEND/O_DIRECTORY; `unlinkat`; `mmap`/`madvise`;
  signalfd (`sys.sigfd`) and the SIGWINCH fd (`sys.winch_fd`) via sys.
- files: `{root}/.git/HEAD`, `{root}/.git` (gitdir file), `{root}/AGENTS.md`, scratch `diff.txt` and `prompt.md`
  (`sandbox.scratch`), the key log file, `@` attachments, session files via session/agents.
- env: `AWL_TITLE`, `AWL_WELCOME`, `AWL_STATUS`, `AWL_MODELS`, `HOME`, and in the child shell `VISUAL`/`EDITOR`.
  Mentioned in messages only: `AWL_SANDBOX`, `AWL_SANDBOX_HIDE`, `AWL_NETWORK`, `AWL_MODE`. Set by main: `AWL_FULL`,
  `AWL_DEBUG_KEYS`.
- external programs: `/bin/sh -c 'exec ${VISUAL:-${EDITOR:-vi}} "$1"'`; `git` (through `tools.ownGit`, possibly in the
  sandbox) with `xargs`; `fd` (through `tools.listFiles`); `notify-send` (through `agents.desktop`); clipboard image tools
  (through `image.clipboard`).
- terminal protocol in: CSI/SS3 keys (`A B C D H F Z I O`, `1~ 3~ 4~ 5~ 6~ 200~ 201~`), SGR mouse `<b;x;yM/m`, bracketed
  paste, focus reports, terminal replies (stripped by `look.take`). Out: `?2004h/l`, `?1004h/l`, `?1049h/l`,
  `?1000/1002/1006`, title push/pop `22;2t`/`23;2t`, OSC 2 title, BEL, `\x1b[H\x1b[2J`, cursor moves.

### Zig techniques needing thought
- `linux.termios` with packed flag structs and `cc[V.MIN]` indexing: needs a Blood struct with the exact kernel layout
  (x86-64/arm64 `struct termios`: 4 x u32 flags, `c_line` u8, `c_cc[19]`; `TCGETS` uses the 36-byte kernel struct).
- Three 4 MiB lazily mapped buffers and an `Editor` holding pointers to globals; `editor: ?*Editor` global pointing at a
  stack variable of `repl`: make `Editor` a field of the root state.
- Function-pointer hooks into other modules (see section 0.3). `runAgent` has a re-entrancy shape: `agent.run()` ->
  (waits in http/llm) -> `sys.maybeTick()` -> `pump()` -> `key()` -> ... -> `dash.tick()`; and `tools.ask` -> `askUser()` ->
  its own poll loop -> `pump()`. In Blood all of this must thread one `mut App`.
- `[max_items][]const u8` (64 KiB of slices on the stack), `[4096]u16`, `[1024]llm.ModelInfo`, `[512]usize`: use `Vec`.
  `filePicker` stores slices inside a `Buf` via `@ptrCast` — just a `Vec<[u8] view>`/`Vec<str>`.
- `linux.dirent64` walking with `@offsetOf` and sentinel-terminated names (`sliceTo`): use the sys cluster's directory
  listing (`std.sys.Fs.list` returns `Vec<DirEntry>`; UNVERIFIED that it reports directory type).
- Sentinel slices `[:0]`, `[_:null]?[*:0]const u8` argv/envp for `execve`.
- `std.meta.stringToEnum(ui.View | ui.ThinkView | quota.Window, arg)`, `std.enums.values(tools.Mode)`, `@tagName`.
- Format specs to reproduce: `{d:>2}`, `{s:<10}`, `{s:<11}`, `{s:<12}`, `{d:.1}`, `{d:.0}`.
- `std` pieces: `mem.{eql, startsWith, endsWith, indexOf, indexOfPos, indexOfScalar, indexOfScalarPos, lastIndexOfScalar,
  indexOfAny, trim, trimEnd, count, splitScalar (with `.reset()`), splitSequence, tokenizeScalar (with `.peek()`),
  tokenizeAny, copyForwards, copyBackwards, sliceTo}`; `ascii.{toLower, isAlphanumeric, startsWithIgnoreCase,
  endsWithIgnoreCase, indexOfIgnoreCase}`; `fmt.{bufPrint, bufPrintZ, parseInt}`; `fs.path.basename`;
  `unicode.{utf8ByteSequenceLength, utf8CountCodepoints}`; `sort.pdq`; `math.divCeil`; `time`.

### Tests (7)
`Paste` filter; `diffKind`; `shownLine`; `looksLikeCommand`; picker `score`; `nearCommand`; `/help` layout at five widths.
All pure. The real coverage is `tests/tui.py` (PTY), `tests/tui_part.py`, `tests/typing_lag.py`, `tests/screen.sh`.

### Strings the suites grep that come from tui (must be byte-exact)
`(before rewind)`, `(current)`, `(this one)`, `/help for commands`, `: hidden by AWL_SANDBOX_HIDE; not attached`,
`AGENTS.md loaded`, `AWL_NETWORK=off: commands cannot use the network in this session, and nobody can approve it`,
`AWL_SANDBOX_HIDE: hidden from the model:`, `AWL_SANDBOX_HIDE: read, write and edit refuse`, `` [The user ran ` ``,
`` ` in the shell: ``, `` allow every ` ``, `` ` command in this session ``, `attach a file`, `attached as`, `awl asks`,
`awl finished`, `background agents in this folder`, `esc again to rewind`, `more below`, `more lines · Ctrl-G shows all`,
`network on`, `no match`, `no sandbox: commands run unconfined`, `no such skill`, `no, go on without it`,
`nothing to undo`, `off (untrusted)`, `off: commands are offline`, `prompt commands`, `put back`,
`rewind to before this prompt`, `selection too large to copy`, `stop the task`, `switch model`, `theme reloaded`,
`unknown command`, `unknown mode:`, `update AGENTS.md (it exists)`, `· ← to see it`, `</file>`, `the clipboard image`,
`a saved prompt`, `a skill`, `resumed`, `new conversation`, plus every row of `/help`.

### Size / risk
~2600 lines of Blood. **High risk**: timing-dependent key handling (burst 8 ms, peek 30 ms, lone Esc per tick, 350 ms
after the view closes, 1 s quiet period, 2 s rewind arm), re-entrant event loop, termios layout, fork/exec. The pure parts
(Paste, layout, score, nearCommand, helpText, diffKind, shownLine, keylog escaping, footer) are easy and testable first.

---------------------------------------------------------------------------------------------------

## 5. Dependency-ordered porting sequence (this cluster)

Prerequisites from other clusters: `sys` (fds, time, term size, env, poll/ioctl, the tick/settle/event hooks),
`buf` replacement, `fit`, `look`, `ledger`, `wrap`, `lex`, `diff`, `redact`; later `agents`, `session`, `tools`, `agent`,
`selcopy`, `owl`, `image`, `prompts`, `skills`, `sandbox`, `llm`.

1. **`width`/`text` leaf** (new): `utf8_len`, `utf8_decode`, `cells` (screen:252), `cellsOf`/`clipCells`/`step` (ui:1354),
   `rowEnd`, `invisible`, `plainAscii`, `plainText`/`escapeEnd`, `putSafe`-style filters as pure functions. Port their tests.
2. **`screen`** complete (pure except `draw`'s single write). 13 tests.
3. **`ui` core pipeline**: state struct, `put/emit/stash/route/trackCol`, `capture`, `sep/gap/begin`, theme, `sty` etc.,
   `note/warn/err/raw/putLines/shorten`, `Held`. Tests: NO_COLOR, held output, putSafe, long notes, trackCol, shorten.
4. **`ui` markdown** (`plainMd`, `md`, `classify`, `inline_`, links, tables, code, `closeMessage`). 5 markdown tests.
5. **`ui` rows**: `keepOutput/expand`, `tool/callRow/toolOutput/background/resultOf/subFacts/closing/notice`, `diff/Change`,
   plan (`setPlan/checklist/panel`), `status/ruled`, `retrying/retryOver`, `requestFacts`, `runLabel`, `userEcho`,
   `clipboard/lastCodeBlock`. Tests: call rows, change rows, copy.
6. **`ui` reasoning**: `Gist`, `thoughtRows`, `printThought`, `endThinking`, `showThoughts`. 3 tests.
7. **`ui` questions**: `spell`, `wrapCommand`, `askRows`, `askMake`, `askRow/askWords/keyRows/askBlock`, `ask*` API. 2 tests.
8. **`ui` live region**: `zoned`, `liveUp/rowsOver/rowsOf/rowBytes/keepScrolledOff/cutOff`, `region/stage/stateLine`,
   `frame/frameNow/later/paint`, `hold`, `takeDown*`, `startTurn/endTurn/tick`. Test: liveUp. Then PTY tests.
9. **kid rows** (from dash: `Kid`, `pollKids`, `kidRows`, `kidRow`, `ended`, `dur`) — needed by step 8's `stage`; can be
   stubbed to return 0 rows until `agents`/`tools` exist.
10. **`tui` pure parts**: `Paste`, `Editor.layout/insert/cut/prev/next/history/search/histPush`, `score`, `nearCommand`,
    `looksLikeCommand`, `diffKind`, `shownLine`, `helpText`, `keylog`, `footer`, `gitBranch`. 7 tests.
11. **`tui` terminal + editor loop**: `setMode/restore`, `readKeys`, `Editor.byte/read/escape/render/aside/leave`, `pick`,
    `plain()`, `repl` skeleton with `command()`.
12. **`tui` turn driver**: `runAgent`, `pump/key/feedKeys/queueDraft/takeQueued/busyRows`, `askUser`, `shell`, `attach`.
13. **full-screen glue**: `enterFull/leaveFull/fullDraw/scrollKey`, `screen.draw` live.
14. **`dash`** view (list, keys, preview, jobs, inotify) and `tui`'s `dashKey/dashWait/dashboard/openBusyDash/...`.
15. Extras: welcome/owl, `rewind`, `externalEditor`, `showDiff`, pickers for models/resume, notifications, selcopy glue.

## 6. Cross-module interfaces other clusters need from this one

Proposed Blood shape: one root `App` struct owned by `tui.repl`/`main`, with fields `ui: Ui`, `screen: Screen`,
`dash: Dash`, `tui: Tui` (plus the other clusters' states); every function below takes `mut app` (or the sub-state when it
truly needs nothing else). Hooks become enum tags dispatched centrally (section 0.3).

From **ui** (used by agent, tools, llm, main, mcp, owl, log, summary, agents, fit, diff, wrap):
- flags: `quiet, color, no_color, oneshot, json_out, view, think_view, think_rows, think_chosen, started, backgrounded,
  step_no, cwd, reply` (a readable byte buffer: `/copy`, summaries), `View`, `ThinkView`, `End`, `viewThink`.
- printing: `note(str)`, `noteAs(short, str)`, `warn(str)`, `err(str)`, `raw([u8])`, `userEcho`, `interrupted`.
- turn stream (agent/llm): `newTurn`, `reasoning`, `content`, `forming`, `endMessage`, `retrying`, `retryOver`,
  `requestFacts`, `status(End, secs, files, extra)`, `liveStart`.
- tools: `tool(name, text)`, `userTool`, `diff(path, old?, new, asked)`, `toolOutput(text, ok, ms)`, `background(text)`,
  `ask(Question)`, `askKeys`, `answered` (through tui), `shorten`, `plainText`, `plain/muted/accent/fg`, `loadTheme`.
- text helpers (should move to a leaf module): `cellsOf`, `rowEnd` (diff.zig), `invisible` (fit.zig), `screen.cells`
  (fit.zig, wrap.zig, owl.zig).
- owl.zig uses `ui.write`, colours, `ui.raw`, `row_log`.
From **tui** (main only): `repl() -> u8`, `restore()`, `start_full`, `keylog_path`, `bigBuffersLazy()` (drop).
From **dash**: nothing outside this cluster (tui and ui only).
From **screen**: `cells` (everyone), the rest only ui/tui/dash.
Hooks this cluster installs in others (must exist there in some form): `sys.tick` (`pump`, `ui.tick`), `sys.key_fd`,
`sys.settle`/`settle_at` (`ui.frame`), `sys.event`/`event_fd` (`tui.selected`), `sys.catchQuit(restore)`,
`sys.watchResize(resized)`, `tools.ask` (`askUser -> Answer{yes,no,always,cancel}`), `agent.steer` (`takeQueued -> ?text`),
`wrap.Wrap.out` (`ui.emit`).
Data this cluster reads from others at print time (pass as parameters to cut the cycles): `tools.verdict.status`,
`tools.said_to`, `tools.own_at`, `tools.notes`, `tools.running` (preview text, `on`, `last`, `shown`), `tools.mode`,
`tools.isGuarded(path)`, `tools.ask_tool/ask_text/ask_why/ask_command/asking_once`, `tools.todo_marker`,
`tools.shellJobs()`, `tools.endAt()`, `agent.fmtTokens`, `agents.activity`, `summary.noteError`, `look.cursor_row`.

## 7. The hardest 10 pieces

1. **`ui.frameNow` + `region` + `liveUp`/`keepScrolledOff`/`cutOff`** (ui:852-1206): erasing and redrawing the live area
   with relative cursor moves, row diffing, resize handling with a cursor-position query, and the `floor`/`room_above`
   rules that stop the prompt from jumping. Wrong by one row = corrupted scrollback. Only tui.py verifies it end to end.
2. **Global state and hooks -> one `App`** (section 0): 257 mutable globals, ~12 function-pointer hooks and a re-entrant
   loop (`agent.run` -> wait -> tick -> `pump` -> `key` -> `dash.tick` / `askUser` -> `pump`). Needs a design decision
   shared with the sys/agent/tools clusters before any of this code is written.
3. **The `said` buffer and `settleSaid`** (ui:1330-1350, `content`, `tool`, `forming`, `reasoning`, `retrying`): a reply
   is shown live, then either committed as the answer or cut back (`screen.cutTo`) and re-rendered as a remark when a
   tool call follows; interacts with `above`, `sep`, full-screen and the pending buffer.
4. **`ui.toolOutput`** (ui:2549-2726) with `callRow`, `resultOf`, `closing`, notices and the four view levels: ~25
   branches whose exact output the suites compare.
5. **Streaming markdown** (`md`/`classify`/`inline_`/tables/code/links, ui:1795-2321): byte-at-a-time with a 12-byte
   hold, table re-layout with wide characters, OSC 8 links, syntax-coloured code through diff/lex, prose wrapping through
   `wrap.Wrap` (inline) or the prose mark (full-screen).
6. **`tui.askUser` + `ui.askMake`**: the approval dialog's safety rules (single-byte answers only, paste/escape as
   type-ahead, quiet second after the agents view, resize re-ask, form selection roomy/tight/least/tall/none, `s` for the
   whole change) and its exact tinted rendering.
7. **Type-ahead and key timing** (`pump`, `key`, `inBurst`, `Paste`, lone-Esc interrupt, replay into the editor,
   `Editor.byte` timeouts): depends on poll timeouts of 0/8/30/60/250/500/1000 ms and on read-chunk boundaries.
8. **`Editor.render`/`layout`/`upNow`/`aside`** and `pick`: inline redraw with terminal rewrap after resize, windowing
   of tall input, cursor parking; plus full-screen `fullDraw`.
9. **`screen` hold/scroll + wrap + selection** (`collect`, `rowsFrom`, `hangOf`, `at`, `drawRow`): small but subtle
   signed/saturating arithmetic; fully unit-tested, so tractable.
10. **`dash` live view**: inotify-driven refresh, grouping/sorting with nested subagents and jobs, the question-must-be-
    on-screen rule for `y` (hash of the drawn question, 500 ms double-press guard), preview parsing of JSONL by substring,
    safe log tailing (O_NOFOLLOW|O_NONBLOCK + S_IFREG) through `tools.liveText`.

Honourable mentions: raw termios layout and `fork`/`execve` for `$EDITOR` without libc; reproducing Zig `{d:.N}` float
formatting; keeping capacity-truncation behaviour of `Buf` where code depends on it.
