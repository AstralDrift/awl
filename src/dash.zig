//! The ← view: agents and sessions, full screen and live. Background agents report through
//! their status files (agents.zig), so the list and the preview move as they work. From
//! here: open a session at the prompt, start a background agent, message one, answer its
//! questions, stop it, rename, fork or delete a session. A subagent's session (the agent tool's)
//! is listed under its parent's, and while it runs it can be watched as a background agent can.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const ui = @import("ui.zig");
const agents = @import("agents.zig");
const session = @import("session.zig");
const undo = @import("undo.zig");
const tools = @import("tools.zig");
const screen = @import("screen.zig");
const terminal = @import("terminal.zig");
const fit = @import("fit.zig");
const redact = @import("redact.zig");
const prompts = @import("prompts.zig");
const marked = @import("marked.zig");
const Buf = @import("buf.zig").Buf;
const lay = @import("lay.zig");
const Row = agents.Row;

pub const Mouse = struct { button: u8, x: usize, y: usize, up: bool };
pub const Key = union(enum) { none, mouse: Mouse, eof, char: u8, ctrl: u8, up, down, left, right, enter, esc, back, del, tab, pgup, pgdn, home, end, paste_start, paste_end };
pub const Action = union(enum) { close, open: []const u8, forked: []const u8, forked_here: []const u8 };
/// Reads the next key, or .none after `ms` with no input.
pub const Next = *const fn (ms: i32) Key;

const max_rows = 400;
pub var on = false; // open: the terminal is put back through close on exit
var rows_mem = Buf.init(max_rows * @sizeOf(Row));
var rows: []Row = &.{};
const Line = struct { row: u16 = 0, header: u8 = 0, child: bool = false, job: u8 = 0 }; // header 0: a session; 1-4: a section title; child: a subagent's, under its parent; job: a shell job's place in `jobs`, from 1
var lines: [max_rows + 4 + 40]Line = undefined;
var n_lines: usize = 0;
var sel: usize = 0; // index into lines; always a session line when there is one
var sel_name_b: [72]u8 = undefined;
var sel_name_n: usize = 0;
var asked_delete_b: [72]u8 = undefined;
var asked_delete_n: usize = 0;
var top: usize = 0; // first list line shown
var all_folders = false;
var filter_b: [128]u8 = undefined;
var filter_n: usize = 0;
const Mode = enum { list, search, new_agent, message, ask_about, rename, confirm_delete, confirm_stop };
var mode: Mode = .list;
var line_b: [8192]u8 = undefined; // the input line
var line_n: usize = 0;
var pasting = false;
var flash_b: [300]u8 = undefined;
var flash_n: usize = 0;
var flash_bad = false;
var zoom = false; // the preview takes the whole screen
var scroll: usize = 0; // preview lines scrolled up from the end (zoom)
var q_mem = Buf.init(64 << 20); // the selected agent's question, whole
var why_mem = Buf.init(1 << 20);
var why_rows = Buf.init(64 << 20);
var q_drawn: u64 = 0; // a hash of the question the preview shows: y answers no other (0: none, or cut)
var q_opened: u64 = 0; // when y last opened a question instead of allowing it
var q_last: u64 = 0;
var q_over = false; // it is taller than the zoomed preview: PgUp and PgDn move through it
var q_top: usize = 0; // its first row shown then
var frame = Buf.init(1 << 20);
var last_frame = Buf.init(1 << 20);
var pending_b: [48]u8 = undefined; // a just-started agent's prompt: select it when it shows up
var pending_n: usize = 0;
var pending_until: u64 = 0;
var open_b: [600]u8 = undefined;
var this_name: []const u8 = "";

pub fn out(s: []const u8) void {
    sys.writeAll(sys.stdout, s) catch {};
}

fn flash(bad: bool, comptime f: []const u8, a: anytype) void {
    flash_n = if (std.fmt.bufPrint(&flash_b, f, a)) |x| x.len else |_| 0;
    flash_bad = bad;
}

/// This session's turn runs behind the view (← while it works): it shows as running, and
/// opening or forking another session waits until the turn ends.
pub var busy = false;
var last_scan: u64 = 0;
var last_live: u64 = 0;
var ino: sys.fd_t = -1; // session directory; -1: poll on the old intervals
var watch_live = false;
var watch_list = false;
var watch_rows = false;
var written_rows: [max_rows]bool = @splat(false);

/// The inotify fd the view waits on with the keys (-1: none).
pub fn waitFd() sys.fd_t {
    return ino;
}

/// How long the key wait may sleep. Spinner frames stay at 100 ms. With inotify the idle
/// wait is the scan fallback; without it, the old 400 ms poll.
pub fn waitMs() i32 {
    if (spinning()) return 100;
    if (pending_n > 0 and sys.nowNs() < pending_until) return 300; // a just-started agent: same as the old scan
    if (ino >= 0) return if (all_folders) 4000 else 2000;
    return 400;
}

fn stopWatch() void {
    if (ino >= 0) sys.close(ino);
    ino = -1;
    watch_live = false;
    watch_list = false;
    watch_rows = false;
    written_rows = @splat(false);
}

fn startWatch() void {
    stopWatch();
    var db: [400]u8 = undefined;
    const d = session.dirPath(&db) orelse return;
    const mask = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO |
        linux.IN.CLOSE_WRITE | linux.IN.MODIFY | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF |
        linux.IN.ONLYDIR | linux.IN.DONT_FOLLOW;
    ino = agents.watchDir(d, mask);
}

fn written(name: []const u8, live: bool) void {
    const stem = std.fs.path.stem(name);
    for (rows, 0..) |*r, i| if (std.mem.eql(u8, std.fs.path.stem(r.name()), stem)) {
        if (live and !r.has_live or r.title_n == 0) watch_list = true;
        written_rows[i] = true;
        watch_rows = true;
        return;
    };
    if (live or !all_folders and agents.isForeign(session.start_cwd, name)) return;
    if (rows.len == max_rows and std.mem.order(u8, name, rows[max_rows - 1].name()) == .lt) return;
    watch_list = true;
}

fn drainWatch() void {
    if (ino < 0) return;
    var rewatch = false;
    var b: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const rc = linux.read(ino, &b, b.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    rewatch = true;
                    watch_list = true;
                    watch_live = true;
                    break;
                }
                var off: usize = 0;
                while (off + @sizeOf(linux.inotify_event) <= rc) {
                    const ev: *const linux.inotify_event = @ptrCast(@alignCast(&b[off]));
                    off += @sizeOf(linux.inotify_event) + ev.len;
                    if (ev.mask & (linux.IN.Q_OVERFLOW | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.IGNORED) != 0) {
                        watch_list = true;
                        watch_live = true;
                        if (ev.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.IGNORED) != 0) rewatch = true;
                        continue;
                    }
                    const name = ev.getName() orelse continue;
                    const created = ev.mask & (linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO) != 0;
                    const live = std.mem.endsWith(u8, name, ".live");
                    if (created and agents.isForeign(session.start_cwd, name)) agents.forgetForeign();
                    if (created or std.mem.endsWith(u8, name, ".title")) {
                        watch_list = true;
                    } else if (live or std.mem.endsWith(u8, name, ".jsonl")) written(name, live);
                }
            },
            .INTR => continue,
            else => break,
        }
    }
    if (rewatch) startWatch();
}

pub fn run(next: Next) Action {
    open();
    defer close();
    return loop(next);
}

/// Keys from `next` until the view is done (it stays open: close() takes it down).
pub fn loop(next: Next) Action {
    while (true) {
        draw();
        if (feed(next(waitMs()))) |a| return a;
        refresh();
    }
}

/// Take the screen and show the view.
pub fn open() void {
    on = true;
    this_name = std.fs.path.basename(session.path);
    @import("ui.zig").sceneEnd();
    if (!screen.on) terminal.enterAlt(out);
    out(@import("vector.zig").hide());
    out("\x1b[?25l\x1b[H\x1b[2J");
    mode = .list;
    pasting = false;
    zoom = false;
    scroll = 0;
    flash_n = 0;
    pv_name_n = 0;
    last_frame.reset();
    selectName(this_name);
    sel_job = 0;
    tail_key = .{ 0, 0, 0, 0 };
    rescan();
    if (n_lines > 1 and lines[0].header == 1) { // something needs an answer: start there
        sel = 1;
        remember();
    }
    last_scan = sys.nowNs();
    last_live = last_scan;
    startWatch();
}

pub fn again() void {
    out("\x1b[?25l\x1b[H\x1b[2J");
    last_frame.reset();
    draw();
}

/// Give the screen back.
pub fn close() void {
    on = false;
    stopWatch();
    out("\x1b[0m\x1b[H\x1b[2J\x1b[?25h");
    if (!screen.on) terminal.leaveAlt(out);
    agents.forgetForeign();
    rows_mem.free();
    frame.free();
    last_frame.free();
    pv.free();
    pv_rows.free();
    pv_rows_width = null;
    tail.free();
    q_mem.free();
    why_mem.free();
    why_rows.free();
}

/// One key; an action when the view is done.
pub fn feed(k: Key) ?Action {
    return switch (k) {
        .none => null,
        .eof => .close,
        else => key(k),
    };
}

/// Without a key loop of its own (a turn runs): read the live state and redraw.
pub fn tick() void {
    refresh();
    draw();
}

/// Re-read what moves: on a session-directory event, else on the old intervals as a fallback
/// (a crash releases a lock without writing the status file).
fn refresh() void {
    drainWatch();
    const now = sys.nowNs();
    const was = jobIds();
    jobs = tools.jobViews(&jobs_b);
    if (!std.mem.eql(usize, &was, &jobIds())) rebuild();
    const live_every: u64 = if (ino >= 0) 2000 else 250;
    if (watch_live or now -| last_live > live_every * std.time.ns_per_ms) {
        last_live = now;
        watch_live = false;
        for (rows) |*r| if (r.has_live) r.refreshLive();
        rebuild();
    }
    const every: u64 = if (pending_n > 0 and now < pending_until) 300 else if (all_folders) 4000 else 2000;
    if (watch_list or now -| last_scan > every * std.time.ns_per_ms) {
        last_scan = now;
        watch_list = false;
        rescan();
    } else if (watch_rows) {
        for (rows, written_rows[0..rows.len]) |*r, d| if (d) r.refreshFiles();
        rebuild();
    }
    if (watch_rows) written_rows = @splat(false);
    watch_rows = false;
}

// ---- the list ----

fn rescan() void {
    if (rows_mem.len == 0) _ = rows_mem.extend(max_rows * @sizeOf(Row));
    jobs = tools.jobViews(&jobs_b);
    const all = @as([*]Row, @ptrCast(@alignCast(rows_mem.items().ptr)))[0..max_rows];
    rows = agents.scan(if (all_folders) null else session.start_cwd, all);
    if (pending_n > 0) {
        for (rows) |*r| if (std.mem.startsWith(u8, r.title(), pending_b[0..pending_n])) {
            selectName(r.name());
            sel_job = 0;
            pending_n = 0;
            break;
        };
        if (sys.nowNs() > pending_until) pending_n = 0;
    }
    rebuild();
}

fn isThis(r: *const Row) bool {
    return std.mem.eql(u8, r.name(), this_name);
}

/// 0 needs you, 1 running, 2 the rest.
fn group(r: *const Row) u8 {
    if (!r.has_live or !r.live.alive or isThis(r)) return 2;
    if (r.live.kind == .bg and r.live.state == .waiting) return 0;
    if (r.live.state == .running or r.live.state == .waiting) return 1;
    return 2;
}

/// A subagent's session whose parent is in the list: it is shown under that one.
fn underParent(r: *const Row) bool {
    if (r.parent_n == 0) return false;
    for (rows) |*p| if (std.mem.eql(u8, p.name(), r.parent())) return true;
    return false;
}

/// A subagent while it runs, or a background agent: its own process, watched here.
fn watchable(r: *const Row) bool {
    return r.has_live and r.live.alive and r.live.kind != .tui;
}

fn matches(r: *const Row) bool {
    if (filter_n == 0) return true;
    const q = filter_b[0..filter_n];
    return std.ascii.indexOfIgnoreCase(r.title(), q) != null or std.ascii.indexOfIgnoreCase(r.cwd(), q) != null;
}

/// Group, filter and order the rows into `lines`; keep the selection on the same session.
fn rebuild() void {
    var idx: [max_rows]u16 = undefined;
    var k: usize = 0;
    for (rows, 0..) |*r, i| if (!underParent(r) and matches(r)) {
        idx[k] = @intCast(i);
        k += 1;
    };
    const C = struct {
        fn lt(_: void, a: u16, b: u16) bool {
            const ra = &rows[a];
            const rb = &rows[b];
            const ga = group(ra);
            const gb = group(rb);
            if (ga != gb) return ga < gb;
            if (isThis(ra) != isThis(rb)) return isThis(ra);
            if (ra.mtime != rb.mtime) return ra.mtime > rb.mtime;
            return a < b;
        }
    };
    std.sort.pdq(u16, idx[0..k], {}, C.lt);
    n_lines = 0;
    var prev: u8 = 255;
    for (idx[0..k]) |i| {
        const g = group(&rows[i]);
        if (g != prev) {
            if (g == 2) jobLines(); // what runs, then the sessions
            lines[n_lines] = .{ .header = g + 1 };
            n_lines += 1;
            prev = g;
        }
        lines[n_lines] = .{ .row = i };
        n_lines += 1;
        var j = rows.len; // its subagents, oldest first (rows are newest first)
        while (j > 0) {
            j -= 1;
            if (rows[j].parent_n == 0 or !std.mem.eql(u8, rows[j].parent(), rows[i].name())) continue;
            lines[n_lines] = .{ .row = @intCast(j), .child = true };
            n_lines += 1;
        }
    }
    if (prev != 2) jobLines();
    sel = 0;
    var found = false;
    for (lines[0..n_lines], 0..) |l, i| if (if (l.job != 0 or sel_job != 0) l.job != 0 and jobs[l.job - 1].id == sel_job else l.header == 0 and std.mem.eql(u8, rows[l.row].name(), sel_name_b[0..sel_name_n])) {
        sel = i;
        found = true;
        break;
    };
    if (!found) {
        while (sel < n_lines and lines[sel].header != 0) sel += 1;
        remember();
    }
}

fn selected() ?*Row {
    if (sel >= n_lines or lines[sel].header != 0 or lines[sel].job != 0) return null;
    return &rows[lines[sel].row];
}

fn selectedJob() ?*const JobView {
    if (sel >= n_lines or lines[sel].job == 0) return null;
    return &jobs[lines[sel].job - 1];
}

fn remember() void {
    sel_job = if (selectedJob()) |j| j.id else 0;
    const r = selected() orelse return;
    selectName(r.name());
}

fn selectName(name: []const u8) void {
    sel_name_n = if (name.len <= sel_name_b.len) name.len else 0;
    @memcpy(sel_name_b[0..sel_name_n], name[0..sel_name_n]);
}

/// Move the selection by `d` sessions (section titles are skipped).
fn move(d: isize) void {
    var i: isize = @intCast(sel);
    var left = if (d < 0) -d else d;
    const step: isize = if (d < 0) -1 else 1;
    while (left > 0) {
        var j = i + step;
        while (j >= 0 and j < n_lines and lines[@intCast(j)].header != 0) j += step;
        if (j < 0 or j >= n_lines) break;
        i = j;
        left -= 1;
    }
    sel = @intCast(i);
    scroll = 0;
    q_top = 0;
    remember();
}

fn spinning() bool {
    if (busy) return true;
    for (rows) |*r| if (r.has_live and r.live.alive and r.live.state == .running) return true;
    for (jobs) |*j| if (j.end == 0) return true;
    return false;
}

fn spinFrame() []const u8 {
    return @import("look.zig").spin(100);
}

// ---- keys ----

fn key(k: Key) ?Action {
    if (k == .paste_start or k == .paste_end) {
        pasting = k == .paste_start;
        return null;
    }
    // pasted text fills an input line; in the list its letters are not keys (y would answer an agent, x stop one)
    if (pasting and (mode == .list or mode == .confirm_delete or mode == .confirm_stop)) return null;
    if (mode != .list) return inputKey(k);
    if (selectedJob()) |j| if (jobKey(k, j)) return null;
    const r = selected();
    var pb: [600]u8 = undefined;
    switch (k) {
        .up => move(-1),
        .down => move(1),
        .pgup => if (zoom and q_over) {
            q_top -|= 10;
        } else if (zoom) {
            scroll += 10;
        } else move(-10),
        .pgdn => if (zoom and q_over) {
            q_top += 10;
        } else if (zoom) {
            scroll -|= 10;
        } else move(10),
        .home => move(-max_rows),
        .end => move(max_rows),
        .left => {
            if (!zoom) return .close;
            zoom = false;
        },
        .esc => {
            if (zoom) {
                zoom = false;
            } else if (filter_n > 0) {
                filter_n = 0;
                rebuild();
            } else return .close;
        },
        .ctrl => |c| if (c == 3) return .close,
        .tab => {
            all_folders = !all_folders;
            rescan();
        },
        .enter, .right => if (r) |x| {
            if (isThis(x)) return .close;
            if (lines[sel].child) { // a subagent's session is its parent's to continue: watch it here
                zoom = !zoom;
                scroll = 0;
                return null;
            }
            if (x.has_live and x.live.alive) {
                if (x.live.kind == .bg) {
                    zoom = !zoom;
                    scroll = 0;
                } else flash(true, "open in another terminal (pid {d})", .{x.live.pid});
                return null;
            }
            if (busy) {
                flash(true, "this session is still working: open another when its turn ends", .{});
                return null;
            }
            const p = x.path(&open_b);
            return .{ .open = p };
        },
        .back, .del => if (r) |x| {
            if (isThis(x) or (x.has_live and x.live.alive)) {
                flash(true, "in use: stop it first", .{});
            } else askDelete(x);
        },
        .char => |c| switch (c) {
            'q' => return .close,
            ' ' => {
                zoom = !zoom;
                scroll = 0;
            },
            'k' => move(-1),
            'j' => move(1),
            '/' => startInput(.search, filter_b[0..filter_n]),
            'n' => startInput(.new_agent, ""),
            'm' => if (r) |x| {
                if (isThis(x)) {
                    flash(true, "this is the session at your prompt: type there", .{});
                } else if (lines[sel].child) {
                    flash(true, "a subagent is continued by its parent only", .{});
                } else if (x.has_live and x.live.alive and x.live.kind == .tui) {
                    flash(true, "open in another terminal (pid {d}): type there", .{x.live.pid});
                } else startInput(.message, "");
            },
            'r' => if (r) |x| startInput(.rename, x.title()),
            'f' => if (r) |x| {
                if (lines[sel].child) {
                    flash(true, "a subagent is continued by its parent only", .{});
                    return null;
                }
                if (busy) {
                    flash(true, "this session is still working: fork when its turn ends", .{});
                    return null;
                }
                const src = x.path(&pb);
                if (!isThis(x) and (if (x.has_live and x.live.alive) x.live.state == .running or x.live.state == .waiting else session.locked(src))) {
                    flash(true, "that session is still working: fork when its turn ends", .{});
                    return null;
                }
                if (!isThis(x) and session.asksBeforeLosingItsEnd()) {
                    flash(true, "not forked: this conversation's end is not saved (full disk); f again leaves it", .{});
                    return null;
                }
                const p = fork(if (isThis(x)) session.path else src, &open_b) catch |e| {
                    flash(true, "{s}", .{session.whyNoFork(e)});
                    return null;
                };
                return if (isThis(x)) .{ .forked_here = p } else .{ .forked = p };
            },
            'x' => if (r) |x| {
                if (watchable(x) and x.live.pid > 0) {
                    _ = linux.kill(x.live.pid, .INT);
                    flash(false, "stopping “{s}”…", .{short(x.title(), 40)});
                } else flash(true, "not running", .{});
            },
            'e' => if (r) |x| {
                if (!waits(x)) {
                    flash(true, "nothing to ask about: only an agent that waits for your answer", .{});
                } else if (!x.live.explains) {
                    flash(true, "this agent runs an older awl, which cannot be asked", .{});
                } else startInput(.ask_about, "");
            },
            'y', 'd', 'a' => if (r) |x| {
                if (x.has_live and x.live.alive and x.live.state == .waiting) {
                    if (c != 'd' and (sys.nowNs() -| q_opened < 500 * std.time.ns_per_ms or q_drawn == 0 or q_drawn != std.hash.Wyhash.hash(1, agents.readQuestion(x.path(&pb), &q_mem)))) {
                        zoom = true; // nobody allows what was not on the screen, nor with a double press or a held key
                        q_opened = sys.nowNs();
                        q_top = 0;
                        flash(true, "read the question first: y then allows it", .{});
                        return null;
                    }
                    const ans: []const u8 = switch (c) {
                        'y' => "y",
                        'a' => "a",
                        else => "n",
                    };
                    if (!agents.putSidecar(x.path(&pb), ".answer", ans)) {
                        flash(true, "the answer could not be saved: the agent still waits for it", .{});
                        return null;
                    }
                    q_top = 0;
                    flash(false, "{s}", .{if (c == 'd') "denied" else "allowed"});
                } else if (c == 'd') {
                    flash(true, "nothing to deny (⌫ deletes)", .{});
                }
            },
            else => {},
        },
        else => {},
    }
    return null;
}

fn waits(r: *const Row) bool {
    return r.has_live and r.live.alive and r.live.state == .waiting;
}

fn startInput(m: Mode, text: []const u8) void {
    flash_n = 0;
    mode = m;
    line_n = @min(text.len, line_b.len);
    @memcpy(line_b[0..line_n], text[0..line_n]);
    _ = marked.enter(line_b[0..line_n], .typed);
}

fn askDelete(r: *const Row) void {
    const name = r.name();
    asked_delete_n = if (name.len <= asked_delete_b.len) name.len else 0;
    @memcpy(asked_delete_b[0..asked_delete_n], name[0..asked_delete_n]);
    startInput(.confirm_delete, "");
}

fn deleteAsked() void {
    rescan();
    const x = for (rows) |*r| {
        if (std.mem.eql(u8, r.name(), asked_delete_b[0..asked_delete_n])) break r;
    } else return flash(true, "that session is no longer in the list: nothing deleted", .{});
    if (isThis(x) or (x.has_live and x.live.alive)) return flash(true, "in use: stop it first", .{});
    flash(false, "deleted “{s}”", .{short(x.title(), 40)});
    var pb: [600]u8 = undefined;
    agents.remove(x.path(&pb));
    if (selected() == x) move(1);
    rescan();
}

fn inputKey(k: Key) ?Action {
    switch (k) {
        .esc, .left => {
            if (mode == .search) {
                filter_n = 0;
                rebuild();
            }
            mode = .list;
            return null;
        },
        .ctrl => |c| switch (c) {
            3 => {
                mode = .list;
                return null;
            },
            21 => line_n = 0, // Ctrl-U
            else => {},
        },
        .back => while (line_n > 0) {
            line_n -= 1;
            if ((line_b[line_n] & 0xC0) != 0x80) break;
        },
        .enter => if (pasting) {
            addInput('\n');
        } else if (mode == .confirm_delete or mode == .confirm_stop) { // "y deletes · any other key keeps it": Enter keeps it
            mode = .list;
            return null;
        } else return submit(),
        .char => |c| {
            if (mode == .confirm_delete or mode == .confirm_stop) {
                if (c == 'y' or c == 'Y') return submit();
                mode = .list;
                return null;
            }
            var one = [1]u8{c};
            const pasted = pasting and (mode == .message or mode == .new_agent or mode == .ask_about);
            addInput(marked.enter(&one, if (pasted) .pasted else .typed).bytes[0]);
        },
        .tab => addInput(' '),
        else => {},
    }
    if (mode == .search) {
        filter_n = @min(line_n, filter_b.len);
        @memcpy(filter_b[0..filter_n], line_b[0..filter_n]);
        rebuild();
    }
    return null;
}

fn addInput(c: u8) void {
    if (line_n < line_b.len) {
        line_b[line_n] = c;
        line_n += 1;
    } else flash(true, "the line is full: the rest was not added", .{});
}

fn notSent(m: Mode, why: []const u8) void {
    mode = m;
    flash(true, "{s}; not sent", .{why});
}

fn submit() ?Action {
    const m = mode;
    mode = .list;
    const text = marked.Text{ .bytes = std.mem.trim(u8, line_b[0..line_n], " \n\t") };
    const empty = text.bytes.len == 0;
    var pb: [600]u8 = undefined;
    const r = selected();
    const agent = @import("agent.zig");
    var full = Buf.init(16 << 20);
    defer full.free();
    var plain = Buf.init(line_b.len);
    defer plain.free();
    text.addPlain(&plain);
    var sent: []const u8 = plain.items();
    if (m == .message or m == .new_agent) sent = prompts.withSkills(text, &full) catch {
        notSent(m, prompts.skill_refusal.items());
        return null;
    };
    switch (m) {
        .list, .search => {},
        .confirm_stop => stopSelected(),
        .new_agent => if (!empty) {
            if (agents.spawn(text, null, agent.cfg.model, @tagName(tools.mode))) {
                flash(false, "◆ started a background agent · it shows up here in a moment", .{});
                pending_n = @min(plain.len, pending_b.len);
                @memcpy(pending_b[0..pending_n], plain.items()[0..pending_n]);
                while (pending_n > 0 and (pending_b[pending_n - 1] & 0x80) != 0) pending_n -= 1; // never half a character
                for (pending_b[0..pending_n]) |*c| if (c.* == '\n' or c.* == '\t') {
                    c.* = ' ';
                };
                pending_until = sys.nowNs() + 6 * std.time.ns_per_s;
            } else notSent(m, "could not start an agent");
        },
        .message => if (!empty) if (r) |x| {
            const p = x.path(&pb);
            if (x.has_live and x.live.alive and x.live.kind == .bg) {
                if (agents.sendInbox(p, sent)) flash(false, "sent · it reads it before its next step", .{}) else notSent(m, "could not reach the agent");
            } else if (agents.spawn(text, p, agent.cfg.model, @tagName(tools.mode))) {
                flash(false, "◆ continuing “{s}” in the background", .{short(x.title(), 40)});
            } else notSent(m, "could not start an agent");
        } else notSent(m, "no session is selected"),
        .ask_about => {
            const x = r orelse return null;
            if (!waits(x) or !x.live.explains) {
                flash(true, "the agent no longer waits: not asked", .{});
                return null;
            }
            var ask = Buf.init(sent.len + 1);
            defer ask.free();
            ask.byte('e');
            ask.add(sent);
            if (agents.putSidecar(x.path(&pb), ".answer", ask.items())) flash(false, "asked · the model's answer comes under the question", .{}) else notSent(m, "could not reach the agent");
        },
        .rename => if (r) |x| {
            if (!agents.putSidecar(x.path(&pb), ".title", sent)) {
                mode = m;
                flash(true, "the name could not be saved", .{});
                return null;
            }
            rescan();
        },
        .confirm_delete => deleteAsked(),
    }
    return null;
}

/// Copy a session to a new file (named for now) with the title "… (fork)". Returns its path.
pub fn fork(src: []const u8, buf: []u8) session.NoFork![]const u8 {
    const p = try session.fork(src, buf);
    undo.forked(src, p);
    agents.nameCopy(p, src, agents.fork_mark);
    return p;
}

fn bold() []const u8 {
    return if (ui.color) "\x1b[1m" else "";
}

const cols = fit.cols;
const short = fit.row;

/// The start of `s` that fits `w` columns.
fn cutCols(s: []const u8, w: usize) []const u8 {
    return if (w == 0) "" else s[0..fit.prefix(s, w)];
}

/// One screen row being written: tracks columns so parts line up.
const Out = struct {
    b: *Buf,
    col: usize = 0,
    quiet: bool = false,
    fn sgr(o: *Out, s: []const u8) void {
        if (o.quiet) o.b.add(ui.plain());
        o.quiet = s.ptr == ui.muted().ptr;
        o.b.add(s);
    }
    /// `s` with control characters made harmless, in at most `w` columns (… when cut).
    fn text(o: *Out, s: []const u8, w: usize) void {
        o.col += fit.addRow(o.b, s, w);
    }
    fn pad(o: *Out, to: usize) void {
        while (o.col < to) : (o.col += 1) o.b.byte(' ');
    }
};

fn ago(secs: i64, buf: []u8) []const u8 {
    const s = @max(secs, 0);
    if (s < 60) return "now";
    if (s < 3600) return std.fmt.bufPrint(buf, "{d}m", .{@divFloor(s, 60)}) catch "";
    if (s < 86400) return std.fmt.bufPrint(buf, "{d}h", .{@divFloor(s, 3600)}) catch "";
    return std.fmt.bufPrint(buf, "{d}d", .{@divFloor(s, 86400)}) catch "";
}

fn dur(secs: u32, buf: []u8) []const u8 {
    if (secs < 60) return std.fmt.bufPrint(buf, "{d}s", .{secs}) catch "";
    if (secs < 3600) return std.fmt.bufPrint(buf, "{d}m {d}s", .{ secs / 60, secs % 60 }) catch "";
    return std.fmt.bufPrint(buf, "{d}h {d}m", .{ secs / 3600, secs / 60 % 60 }) catch "";
}

const Look = struct { icon: []const u8, color: []const u8, word: []const u8, detail: []const u8 = "", loud: bool = false };

/// How a session shows: icon, color, a state word and a detail line.
fn look(r: *const Row, buf: []u8) Look {
    const spin = spinFrame();
    if (isThis(r) and busy) return .{ .icon = spin, .color = ui.accent(), .word = "running", .detail = if (r.has_live) runningText("this session · ", &r.live, buf) else "this session · working" };
    if (isThis(r)) return .{ .icon = "●", .color = ui.accent(), .word = "this session", .detail = "at your prompt" };
    if (!r.has_live or r.final.state != .idle) return ended(r, buf);
    const l = &r.live;
    if (l.alive and l.kind == .tui) return .{ .icon = if (l.state == .running) spin else "◉", .color = ui.accent(), .word = "open in another terminal", .detail = if (l.state == .running) runningText("", l, buf) else "idle" };
    return switch (agents.shownState(l)) {
        .waiting => .{ .icon = "?", .color = ui.yellow(), .word = "needs you", .loud = true, .detail = std.fmt.bufPrint(buf, "wants to {s}", .{l.question()}) catch "" },
        .running => .{ .icon = spin, .color = ui.accent(), .word = "running", .detail = runningText("", l, buf) },
        .done, .failed, .stopped, .timed_out => ended(r, buf),
        .idle => .{ .icon = "○", .color = ui.muted(), .word = "saved" },
    };
}

fn runningText(before: []const u8, l: *const agents.Info, buf: []u8) []const u8 {
    const f = &l.facts;
    if (f.of > 0 and f.item.n > 0) return std.fmt.bufPrint(buf, "{s}{d} of {d} · {s}", .{ before, f.done, f.of, f.item.get() }) catch before;
    var pb: [40]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}{s}step {d} · {s}", .{ before, unfinished(f, "", " · ", &pb), l.step, l.doing() }) catch before;
}

fn unfinished(f: *const Facts, before: []const u8, after: []const u8, buf: []u8) []const u8 {
    if (f.done >= f.of) return "";
    return std.fmt.bufPrint(buf, "{s}{d} of {d}{s}", .{ before, f.done, f.of, after }) catch "";
}

const Facts = @import("glance.zig").Facts;
const Remembered = struct { name: u64 = 0, size: u64 = 0, kept: agents.Kept = .{} };
var remembered: [256]Remembered = @splat(.{});

fn keptOf(r: *const Row) *const agents.Kept {
    const name = @max(std.hash.Wyhash.hash(0, r.name()), 1);
    const slot = &remembered[name % remembered.len];
    if (slot.name != name or slot.size != r.size) {
        var pb: [600]u8 = undefined;
        slot.* = .{ .name = name, .size = r.size, .kept = agents.keptOf(r.path(&pb)) };
    }
    return &slot.kept;
}

fn factsOf(r: *const Row) *const Facts {
    return if (r.has_live and r.live.facts.known) &r.live.facts else &keptOf(r).facts;
}

fn lastTurn(r: *const Row, buf: []u8) []const u8 {
    const last = &keptOf(r).last;
    var db: [32]u8 = undefined;
    const took = dur(std.math.lossyCast(u32, last.ms / 1000), &db);
    return switch (last.state) {
        .done => std.fmt.bufPrint(buf, "last turn {s}", .{took}) catch "",
        .stopped => std.fmt.bufPrint(buf, "last turn stopped after {s}", .{took}) catch "",
        .timed_out => std.fmt.bufPrint(buf, "last turn timed out after {s}", .{took}) catch "",
        .failed => std.fmt.bufPrint(buf, "last turn failed{s}{s}", .{ if (last.why_n > 0) ": " else "", last.why() }) catch "last turn failed",
        else => "",
    };
}

const Under = struct {
    b: [1000]u8 = undefined,
    n: usize = 0,
    loud: bool = false,
    quiet_b: [48]u8 = undefined,
    quiet_n: usize = 0,
    facts: *const Facts = &.{},

    fn part(u: *Under, s: []const u8) void {
        if (s.len == 0) return;
        if (u.n > 0) u.put(" · ");
        u.put(s);
    }
    fn put(u: *Under, s: []const u8) void {
        const l = agents.cutUtf8(s, u.b.len - u.n);
        @memcpy(u.b[u.n..][0..l.len], l);
        u.n += l.len;
    }
    fn text(u: *const Under) []const u8 {
        return u.b[0..u.n];
    }
    fn quiet(u: *const Under) []const u8 {
        return u.quiet_b[0..u.quiet_n];
    }
    fn empty(u: *const Under) bool {
        return u.n == 0 and u.facts.plus + u.facts.minus == 0 and u.facts.pr.n == 0;
    }
};

fn under(li: usize) Under {
    var u = Under{};
    var lb: [600]u8 = undefined;
    const l = lines[li];
    if (l.job != 0) {
        u.part(jobLook(&jobs[l.job - 1], &lb).detail);
        return u;
    }
    const r = &rows[l.row];
    const lk = look(r, &lb);
    u.loud = lk.loud;
    u.facts = factsOf(r);
    const saved = lk.color.ptr == ui.muted().ptr;
    const elsewhere = r.has_live and r.live.alive and r.live.kind == .tui and !isThis(r);
    if (all_folders) u.part(std.fs.path.basename(r.cwd()));
    if (elsewhere) u.part(lk.word);
    u.part(lk.detail);
    if (lk.detail.len == 0 and !r.fork_said) u.part(r.fork());
    var tb: [400]u8 = undefined;
    if (saved) u.part(lastTurn(r, &tb));
    const runs = r.has_live and r.live.alive and (r.live.state == .running or r.live.state == .waiting);
    if (!runs) u.part(unfinished(u.facts, "", "", &tb));
    if (watchable(r) and r.live.quiet() > 0) {
        var db: [32]u8 = undefined;
        u.quiet_n = if (std.fmt.bufPrint(&u.quiet_b, " · quiet {s}", .{dur(r.live.quiet(), &db)})) |q| q.len else |_| 0;
    }
    return u;
}

fn height(li: usize) usize {
    if (lines[li].header != 0) return if (li == 0) 1 else 2;
    return if (under(li).empty()) 1 else 2;
}

fn heightUpTo(most: usize) usize {
    var n: usize = 0;
    for (0..n_lines) |li| {
        n += height(li);
        if (n >= most) return most;
    }
    return n;
}

fn scrollToSelected(room: usize) void {
    if (n_lines == 0 or room == 0) return;
    var first = sel;
    var used = height(sel);
    while (first > 0 and used + height(first - 1) <= room) {
        first -= 1;
        used += height(first);
    }
    top = std.math.clamp(top, first, sel);
    if (top > first and lines[top].header == 0 and lines[top - 1].header != 0) top -= 1;
}

/// A subagent or background agent that no longer runs: how its last run ended, and why (Row.final).
fn ended(r: *const Row, buf: []u8) Look {
    const f = &r.final;
    const changed = if (r.has_live) r.live.changed else 0;
    var db: [32]u8 = undefined;
    var cb: [48]u8 = undefined;
    const took = dur(std.math.lossyCast(u32, f.ms / 1000), &db);
    const why: [2][]const u8 = if (f.why_n > 0) .{ ": ", f.why() } else .{ "", "" };
    return switch (if (f.state == .idle and r.has_live) agents.shownState(&r.live) else f.state) {
        .done => .{ .icon = "✓", .color = ui.green(), .word = "done", .detail = std.fmt.bufPrint(buf, "done in {s}{s}", .{ took, if (changed > 0) (std.fmt.bufPrint(&cb, " · {d} file{s} changed", .{ changed, if (changed == 1) "" else "s" }) catch "") else "" }) catch "" },
        .failed => .{ .icon = "✗", .color = ui.red(), .word = "failed", .detail = if (f.why_n == 0) "ended unexpectedly" else std.fmt.bufPrint(buf, "failed{s}{s}", .{ why[0], why[1] }) catch "failed" },
        .timed_out => .{ .icon = "✗", .color = ui.red(), .word = "timed out", .detail = std.fmt.bufPrint(buf, "timed out after {s}{s}{s}", .{ took, why[0], why[1] }) catch "timed out" },
        .stopped => .{ .icon = "■", .color = ui.yellow(), .word = "stopped", .loud = true, .detail = std.fmt.bufPrint(buf, "stopped after {s}{s}", .{ took, if (r.parent_n == 0) " · m continues it" else "" }) catch "stopped" },
        else => .{ .icon = "○", .color = ui.muted(), .word = "saved" },
    };
}

fn draw() void {
    const w: usize = sys.termCols();
    const h: usize = sys.termRows();
    q_drawn = 0; // until preview() shows it
    if (w < 20 or h < 8) return;
    frame.reset();
    frame.add("\x1b[?2026h");
    const b = &frame;
    // header
    {
        var o = Out{ .b = b };
        b.print("\x1b[1;1H", .{});
        o.sgr(ui.accent());
        o.sgr(bold());
        o.text(" ◆ awl", 6);
        o.sgr(ui.plain());
        o.sgr(ui.fg());
        o.text("  agents & sessions", 19);
        var run_n: usize = 0;
        var wait_n: usize = 0;
        for (rows) |*r| if (watchable(r)) {
            if (r.live.state == .running) run_n += 1;
            if (r.live.state == .waiting) wait_n += 1;
        };
        var cb: [80]u8 = undefined;
        if (wait_n > 0) {
            o.sgr(ui.yellow());
            o.text(std.fmt.bufPrint(&cb, "   ? {d} need{s} you", .{ wait_n, if (wait_n == 1) "s" else "" }) catch "", 30);
        }
        if (run_n > 0) {
            o.sgr(ui.accent());
            o.text(std.fmt.bufPrint(&cb, "   ◆ {d} running", .{run_n}) catch "", 20);
        }
        var hb: [4096]u8 = undefined;
        var tb2: [4096]u8 = undefined;
        const scope = if (all_folders) "all folders" else tailPath(ui.homeShort(session.start_cwd, &hb), @max(w -| (o.col + 4), 12), &tb2);
        const right_w = @min(cols(scope) + 2, w -| (o.col + 2));
        o.pad(w -| right_w);
        o.sgr(ui.muted());
        o.text(scope, right_w -| 1);
        o.sgr(ui.plain());
        b.add("\x1b[K");
        b.print("\x1b[2;1H{s}", .{ui.muted()});
        for (0..w) |_| b.add("─");
        b.print("{s}\x1b[K", .{ui.plain()});
    }
    const body_top: usize = 3;
    const body_h = h -| 4; // rows 3 .. h-2
    const wide = w >= 110 and !zoom;
    const list_w: usize = if (zoom) 0 else if (wide) @min(@max(w * 45 / 100, 48), 76) else w;
    const list_h: usize = if (zoom) 0 else if (wide) body_h else @max(heightUpTo(body_h * 55 / 100), @min(body_h, 5));
    // preview area
    const pv_x: usize = if (zoom) 1 else if (wide) list_w + 3 else 1;
    const pv_y: usize = if (zoom or wide) body_top else body_top + list_h + 1;
    const pv_w: usize = if (zoom) w -| 2 else if (wide) w -| (list_w + 4) else w -| 2;
    const pv_h: usize = if (zoom or wide) body_h else body_h -| (list_h + 1);
    // list
    scrollToSelected(list_h);
    var li = top;
    var second = false;
    for (0..body_h) |i| {
        const y = body_top + i;
        b.print("\x1b[{d};1H", .{y});
        var o = Out{ .b = b };
        if (i < list_h) {
            if (li < n_lines) {
                const header = lines[li].header != 0;
                const tall = if (header) li > top else height(li) == 2;
                if (header) {
                    if (second or !tall) listLine(&o, li, list_w);
                } else if (second) detailLine(&o, li, list_w) else listLine(&o, li, list_w);
                if (tall and !second) {
                    second = true;
                } else {
                    second = false;
                    li += 1;
                }
            }
            if (n_lines == 0 and i == 1) {
                o.sgr(ui.muted());
                o.text(if (filter_n > 0) "   no session matches" else "   no sessions here yet · n starts a background agent", list_w);
                o.sgr(ui.plain());
            }
        }
        if (wide) {
            o.pad(list_w + 1);
            o.sgr(ui.muted());
            o.text("│", 1);
            o.sgr(ui.plain());
        }
        b.add("\x1b[0m\x1b[K");
    }
    if (!wide and !zoom and pv_y > body_top) {
        b.print("\x1b[{d};1H{s}", .{ pv_y - 1, ui.muted() });
        for (0..w) |_| b.add("─");
        b.print("{s}\x1b[K", .{ui.plain()});
    }
    if (selectedJob()) |j| previewJob(j, pv_x, pv_y, pv_w, pv_h);
    if (selected()) |r| preview(r, pv_x, pv_y, pv_w, pv_h);
    // input or flash line, then the key hints
    b.print("\x1b[{d};1H", .{h - 1});
    var o = Out{ .b = b };
    var cursor: ?[2]usize = null;
    if (mode != .list) {
        var ask_b: [80]u8 = undefined;
        const label: []const u8 = switch (mode) {
            .search => " search › ",
            .new_agent => " new background agent › ",
            .message => " message › ",
            .ask_about => " ask › ",
            .rename => " rename › ",
            .confirm_delete => " delete this session? y/n ",
            .confirm_stop => std.fmt.bufPrint(&ask_b, " stop background job {d} and the processes in its session? y/n ", .{stop_id}) catch "",
            .list => "",
        };
        if (flash_n > 0 and flash_bad) {
            o.sgr(ui.yellow());
            o.text(" ", 1);
            o.text(flash_b[0..flash_n], w / 2);
        }
        o.sgr(ui.accent());
        o.text(label, w);
        o.sgr(ui.fg());
        const room = w -| (o.col + 1);
        var shown = Buf.init(line_b.len);
        defer shown.free();
        (marked.Text{ .bytes = line_b[0..line_n] }).addPlain(&shown);
        var t: []const u8 = shown.items();
        const tc = cols(t);
        if (tc > room) { // show the end of a long line
            var skip = tc - room;
            var i: usize = 0;
            while (skip > 0 and i < t.len) : (skip -= 1) i += std.unicode.utf8ByteSequenceLength(t[i]) catch 1;
            t = t[@min(i, t.len)..];
        }
        o.text(t, room);
        cursor = .{ h - 1, o.col + 1 };
    } else if (flash_n > 0) {
        o.sgr(if (flash_bad) ui.yellow() else ui.green());
        o.text(" ", 1);
        o.text(flash_b[0..flash_n], w -| 2);
    }
    b.add("\x1b[0m\x1b[K");
    b.print("\x1b[{d};1H", .{h});
    o = Out{ .b = b };
    hints(&o, w);
    b.add("\x1b[0m\x1b[K");
    if (cursor) |c| b.print("\x1b[{d};{d}H\x1b[?25h", .{ c[0], c[1] }) else b.add("\x1b[?25l");
    b.add("\x1b[?2026l");
    if (@import("terminal.zig").away or std.mem.eql(u8, frame.items(), last_frame.items())) return;
    out(frame.items());
    last_frame.reset();
    last_frame.add(frame.items());
}

fn listLine(o: *Out, li: usize, w: usize) void {
    const l = lines[li];
    if (l.header != 0) {
        o.sgr(ui.muted());
        o.text(switch (l.header) {
            1 => "   NEEDS YOU",
            2 => "   RUNNING",
            4 => "   BACKGROUND JOBS",
            else => if (all_folders) "   SESSIONS · ALL FOLDERS" else "   SESSIONS",
        }, w);
        o.sgr(ui.plain());
        return;
    }
    const is_sel = li == sel;
    var lb: [600]u8 = undefined;
    const lk = if (l.job != 0) jobLook(&jobs[l.job - 1], &lb) else look(&rows[l.row], &lb);
    o.sgr(ui.accent());
    o.text(if (is_sel) " ▌" else "  ", 2);
    if (l.child) {
        o.sgr(ui.muted());
        o.text("   └", child_indent);
    }
    o.sgr(lk.color);
    o.text(" ", 1);
    o.text(lk.icon, 1);
    o.text(" ", 1);
    o.sgr(ui.plain());
    o.sgr(ui.fg());
    if (is_sel) o.sgr(bold());
    if (l.job != 0) {
        o.text(jobs[l.job - 1].cmd, w -| (o.col + 1));
        return o.sgr(ui.plain());
    }
    const r = &rows[l.row];
    var ab: [16]u8 = undefined;
    const age = if (watchable(r)) dur(r.live.elapsed(), &ab) else ago(sys.wallSec() - r.mtime, &ab); // its running time says more than when its file last changed
    const right = cols(age) + 2;
    if (l.child) o.text(child_mark, w -| o.col);
    const room = w -| (o.col + right + 1);
    const title = shownTitle(r);
    const mark = if (cols(title) > room and room > 2 * agents.fork_mark.len and std.mem.endsWith(u8, title, agents.fork_mark)) agents.fork_mark else "";
    o.text(title[0 .. title.len - mark.len], room - mark.len);
    o.text(mark, mark.len);
    o.sgr(ui.plain());
    o.pad(w -| right);
    o.sgr(ui.muted());
    o.text(age, right);
    o.sgr(ui.plain());
}

const child_indent: usize = 4;
const title_at = 5;
const least_detail = 16;

fn detailLine(o: *Out, li: usize, w: usize) void {
    const u = under(li);
    const l = lines[li];
    o.pad(title_at + if (l.child) child_indent else 0);
    var pb: [24]u8 = undefined;
    var mb: [24]u8 = undefined;
    var plus: []const u8 = "";
    var minus: []const u8 = "";
    if (u.facts.plus + u.facts.minus > 0) {
        plus = std.fmt.bufPrint(&pb, "+{d}", .{u.facts.plus}) catch "";
        minus = std.fmt.bufPrint(&mb, " −{d}", .{u.facts.minus}) catch "";
    }
    var nb: [24]u8 = undefined;
    var pr: []const u8 = if (u.facts.pr.n > 0) std.fmt.bufPrint(&nb, "#{s}", .{u.facts.prNumber()}) catch "" else "";
    const avail = w -| (o.col + 2);
    const said = cols(u.text()) + cols(u.quiet());
    const room = avail -| if (said > 0) @min(said, least_detail) + 2 else 0;
    const dot = " · ";
    if (plus.len > 0 and cols(plus) + cols(minus) + (if (pr.len > 0) cols(dot) + pr.len else 0) > room) {
        plus = "";
        minus = "";
    }
    if (pr.len > room) pr = "";
    const between = if (plus.len > 0 and pr.len > 0) dot else "";
    const right = cols(plus) + cols(minus) + cols(between) + pr.len;
    const left = avail -| if (right > 0) right + 2 else 0;
    o.sgr(if (u.loud) ui.yellow() else ui.muted());
    const quiet_w = cols(u.quiet());
    o.text(u.text(), left -| quiet_w);
    if (lines[li].job == 0 and rows[l.row].has_live and rows[l.row].live.quiet() >= 60) o.sgr(ui.yellow());
    o.text(u.quiet(), left);
    o.sgr(ui.plain());
    if (right == 0) return;
    o.pad(w -| (right + 2));
    o.sgr(ui.green());
    o.text(plus, right);
    o.sgr(ui.red());
    o.text(minus, right);
    o.sgr(ui.plain());
    o.sgr(ui.muted());
    o.text(between, right);
    o.sgr(ui.plain());
    o.sgr(ui.accent());
    o.text(pr, right);
    o.sgr(ui.plain());
}

const child_mark = "agent: "; // before a subagent's title

fn hints(o: *Out, w: usize) void {
    const r = selected();
    const waiting = if (r) |x| waits(x) else false;
    const explains = waiting and r.?.live.explains;
    const running = if (r) |x| watchable(x) else false;
    // zig fmt: off
    const all = [_][2][]const u8{
        .{ "y", "allow" },  .{ "d", "deny" },    .{ "e", "ask" }, .{ "⏎", "open" },    .{ "n", "new agent" }, .{ "m", "message" },
        .{ "x", "stop" },   .{ "r", "rename" },  .{ "f", "fork" },    .{ "⌫", "delete" },   .{ "/", "search" },
        .{ "⇥", if (all_folders) "this folder" else "all folders" }, .{ "space", "expand" }, .{ "esc", "back" },
    };
    // zig fmt: on
    if (mode != .list) {
        o.sgr(ui.muted());
        o.text(if (mode == .confirm_delete) " y deletes · any other key keeps it" else if (mode == .confirm_stop) " y stops it · any other key lets it run" else if (mode == .ask_about) " ⏎ asks why, or type a question · esc cancel" else " ⏎ done · esc cancel · ctrl-u clears", w);
        return;
    }
    if (selectedJob()) |j| {
        o.sgr(ui.muted());
        o.text(if (zoom) " PgUp/PgDn scroll" else " space expand", 24);
        if (j.end == 0) o.text(" · x stop", 9);
        o.text(if (zoom) " · space or esc back" else " · n new agent · / search · esc back", w -| o.col);
        return;
    }
    if (zoom) {
        o.sgr(ui.muted());
        o.text(if (explains) " PgUp/PgDn scroll · m message · x stop · y/d answer · e ask · space or esc back" else " PgUp/PgDn scroll · m message · x stop · y/d answer · space or esc back", w);
        return;
    }
    o.text(" ", 1);
    for (all) |kv| {
        if (!waiting and (kv[0][0] == 'y' or (kv[0][0] == 'd' and kv[0].len == 1))) continue;
        if (!explains and kv[0][0] == 'e' and kv[0].len == 1) continue;
        if (!running and kv[0][0] == 'x') continue;
        if (running and std.mem.eql(u8, kv[0], "⏎")) continue;
        const need = cols(kv[0]) + cols(kv[1]) + 3;
        if (o.col + need > w) break;
        o.sgr(ui.fg());
        o.sgr(bold());
        o.text(kv[0], 8);
        o.sgr(ui.plain());
        o.sgr(ui.muted());
        o.text(" ", 1);
        o.text(kv[1], 20);
        o.text("  ", 2);
    }
    o.sgr(ui.plain());
}

/// The end of a path in at most `w` columns, from a '/' when cut, behind "…".
fn tailPath(p: []const u8, w: usize, ob: []u8) []const u8 {
    const n = cols(p);
    if (n <= w) return p;
    var i: usize = 0;
    var skip = n - (w -| 1);
    while (skip > 0 and i < p.len) : (skip -= 1) i += std.unicode.utf8ByteSequenceLength(p[i]) catch 1;
    var t = p[@min(i, p.len)..];
    if (std.mem.indexOfScalar(u8, t, '/')) |k| t = t[k..];
    return std.fmt.bufPrint(ob, "…{s}", .{t}) catch t;
}

fn shownTitle(r: *const Row) []const u8 {
    if (r.title().len > 0) return r.title();
    return if (isThis(r)) "new conversation" else "(starting…)";
}

// ---- this awl's background shell jobs ----

const JobView = tools.JobView;
var jobs_b: [40]JobView = undefined;
var jobs: []JobView = jobs_b[0..0];
var sel_job: usize = 0; // the id of the selected job (0: a session is selected)
var stop_id: usize = 0; // the job the question is about
var tail = Buf.init(80 << 10); // the end of the selected job's output, ready to show
var tail_key: [4]u64 = .{ 0, 0, 0, 0 }; // job, size, time, whether it ended
const tail_read = 64 << 10;
const lost = 16 << 10; // the longest private key, with something before each line

fn jobIds() [2]usize {
    var sum: usize = 0;
    for (jobs) |j| sum += j.id;
    return .{ jobs.len, sum };
}

fn jobAt(id: usize) ?*const JobView {
    for (jobs) |*j| if (j.id == id) return j;
    return null;
}

fn jobMatches(j: *const JobView) bool {
    return filter_n == 0 or std.ascii.indexOfIgnoreCase(j.cmd, filter_b[0..filter_n]) != null;
}

/// Add the jobs that match the filter to the list, under a title of their own.
fn jobLines() void {
    var any = false;
    for (jobs, 0..) |*j, i| if (jobMatches(j)) {
        if (!any) {
            lines[n_lines] = .{ .header = 4 };
            n_lines += 1;
            any = true;
        }
        lines[n_lines] = .{ .job = @intCast(i + 1) };
        n_lines += 1;
    };
}

/// When the job's log last grew (wall clock seconds) and its size.
fn logStat(j: *const JobView) [2]u64 {
    var st: linux.Statx = undefined;
    var zb: [120]u8 = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, j.log), linux.AT.SYMLINK_NOFOLLOW, .{ .SIZE = true, .MTIME = true }, &st)) != .SUCCESS) return .{ 0, 0 };
    return .{ @intCast(@max(st.mtime.sec, 0)), st.size };
}

fn jobLook(j: *const JobView, buf: []u8) Look {
    var db: [32]u8 = undefined;
    var qb: [32]u8 = undefined;
    const took = dur(std.math.lossyCast(u32, ((if (j.end != 0) j.end else sys.nowNs()) -| j.t0) / std.time.ns_per_s), &db);
    if (j.end == 0) {
        const at = logStat(j)[0];
        const q = std.math.lossyCast(u32, sys.wallSec() - @as(i64, @intCast(at)));
        const quiet = at > 0 and q >= agents.quiet_min;
        return .{ .icon = spinFrame(), .color = ui.accent(), .word = "running", .detail = std.fmt.bufPrint(buf, "running {s}{s}{s}", .{ took, if (quiet) " · no output for " else "", if (quiet) dur(q, &qb) else "" }) catch "" };
    }
    var left_b: [160]u8 = undefined;
    if (j.stopped) return .{ .icon = "■", .color = ui.yellow(), .word = "stopped", .detail = std.fmt.bufPrint(buf, "you stopped it after {s}{s}", .{ took, j.left.but(&left_b) }) catch "" };
    if (j.held) return .{ .icon = "✓", .color = ui.muted(), .word = "ended", .detail = std.fmt.bufPrint(buf, "ended after {s}", .{took}) catch "" };
    return .{ .icon = if (j.code == 0) "✓" else "✗", .color = if (j.code == 0) ui.green() else ui.red(), .word = std.fmt.bufPrint(buf[80..], "exit {d}", .{j.code}) catch "", .detail = std.fmt.bufPrint(buf[0..80], "exit {d} after {s}", .{ j.code, took }) catch "" };
}

/// Read the end of the job's log as it may be shown (tools.liveText). A command can write in /tmp, so a link or a pipe put in the log's place is not opened.
fn loadTail(j: *const JobView) void {
    const st = logStat(j);
    const now = [4]u64{ j.id, st[1], st[0], @intFromBool(j.end != 0) };
    if (std.mem.eql(u64, &now, &tail_key)) return;
    tail_key = now;
    tail.reset();
    const f = sys.open(j.log, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch return;
    defer sys.close(f);
    var sx: linux.Statx = undefined;
    if (linux.errno(linux.statx(f, "", linux.AT.EMPTY_PATH, .{ .SIZE = true, .TYPE = true }, &sx)) != .SUCCESS or sx.mode & linux.S.IFMT != linux.S.IFREG) return;
    const from = sx.size -| tail_read;
    const dst = tail.extend(tail_read);
    var got: usize = 0;
    while (got < dst.len) {
        const n = sys.check(linux.pread(f, dst[got..].ptr, dst.len - got, @intCast(from + got))) catch break;
        if (n == 0) break;
        got += n;
    }
    const text = tools.liveText(dst[0..got], if (from > 0) lost else 0, j.end == 0);
    std.mem.copyForwards(u8, dst[0..text.len], text);
    tail.truncate(text.len);
}

fn previewJob(j: *const JobView, x: usize, y: usize, w: usize, h: usize) void {
    if (w < 16 or h < 3) return;
    var rb = Buf.init(1 << 20);
    defer rb.free();
    var cv = Buf.init(4 << 20);
    defer cv.free();
    var lb: [200]u8 = undefined;
    var mb: [400]u8 = undefined;
    const lk = jobLook(j, &lb);
    wrap(&rb, 'T', if (j.cmd.len >= 296) std.fmt.bufPrint(&mb, "{s}…", .{std.mem.trim(u8, j.cmd, " \n")}) catch j.cmd else j.cmd, w, "", "");
    wrap(&rb, 'S', std.fmt.bufPrint(&mb, "{s} {s} · background job {d}{s}", .{ lk.icon, lk.detail, j.id, if (j.held) " · left running by a command that ended" else "" }) catch "", w, "", "  ");
    wrap(&rb, 'S', std.fmt.bufPrint(&mb, "log: {s}", .{j.log}) catch "", w, "  ", "    ");
    rb.add("_\n");
    loadTail(j);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, tail.items(), "\n"), '\n');
    while (it.next()) |l| {
        if (zoom) {
            var one = Buf.init(1 << 20);
            defer one.free();
            _ = lay.lay(&one, l, .{ .w = w });
            var laid = std.mem.splitScalar(u8, one.items(), '\n');
            while (laid.next()) |row| cv.print("t{s}\n", .{row});
        } else {
            cv.byte('t');
            _ = fit.add(&cv, l, w);
            cv.byte('\n');
        }
    }
    if (tail.len == 0) {
        cv.reset();
        cv.add(if (tail_key[1] > 0) "t(output that may be part of a key is not shown)\n" else if (j.end == 0) "t(no output yet)\n" else "t(no output)\n");
    }
    paint(rb.items(), cv.items(), x, y, w, h);
}

/// A key while a job is selected. False: it is not the job's.
fn jobKey(k: Key, j: *const JobView) bool {
    switch (k) {
        .enter, .right => zoom = !zoom,
        .back, .del => flash(true, "a job goes from the list when awl ends", .{}),
        .char => |c| switch (c) {
            ' ' => zoom = !zoom,
            'x' => if (j.end == 0) {
                stop_id = j.id;
                startInput(.confirm_stop, "");
            } else flash(true, "it has ended", .{}),
            'm', 'r', 'f', 'y', 'd', 'a' => flash(true, "a shell job: x stops it", .{}),
            else => return false,
        },
        else => return false,
    }
    scroll = 0;
    return true;
}

fn stopSelected() void {
    const how = tools.stopJob(stop_id);
    jobs = tools.jobViews(&jobs_b);
    const left = if (jobAt(stop_id)) |j| j.left else tools.Left{};
    var left_b: [160]u8 = undefined;
    switch (how) {
        .stopped => flash(false, "job {d} stopped{s} · the model is told with its next tool result or your next prompt", .{ stop_id, left.but(&left_b) }),
        .ended => flash(true, "job {d} had already ended", .{stop_id}),
        .left => flash(true, "job {d}: not all of it has ended yet; it may have started something in a session of its own", .{stop_id}),
    }
    rebuild();
}

// ---- the rows above the timer line while a turn runs: one per subagent and background agent ----

/// A subagent of this session, or a background agent of this folder, that runs or ended in this turn.
const Kid = struct {
    path_b: [512]u8 = undefined,
    path_n: usize = 0,
    title_b: [160]u8 = undefined,
    title_n: usize = 0,
    here: bool = false, // started in this folder
    seen: bool = false, // in this poll
    up: bool = false, // its process has written its status (a follow-up's file may still have the last run's)
    info: agents.Info = .{},
    final: agents.Final = .{},
    fn path(k: *const Kid) []const u8 {
        return k.path_b[0..k.path_n];
    }
    fn state(k: *const Kid) agents.State {
        return if (k.final.state != .idle) k.final.state else agents.shownState(&k.info);
    }
    fn runs(k: *const Kid) bool {
        return k.final.state == .idle;
    }
};
var kids: [32]Kid = undefined;
var kids_n: usize = 0;

/// Read the status files again: this awl's subagents, and with `bg` the background agents too.
pub fn pollKids(bg: bool) void {
    for (kids[0..kids_n]) |*k| k.seen = false;
    var cb: [24]tools.Child = undefined;
    for (tools.children(&cb)) |c| {
        const k = kidAt(c.path) orelse break;
        k.seen = true;
        const had = agents.readLive(c.path, &k.info);
        k.up = had and k.info.pid == c.pid;
        k.final = if (k.up and k.info.alive or !k.up and !ran(c.pid)) .{} else agents.finalOf(c.path, true);
    }
    if (bg) _ = agents.poll(null, &bgKid);
    var n: usize = 0;
    for (kids[0..kids_n]) |*k| if (k.seen) {
        if (&kids[n] != k) kids[n] = k.*;
        n += 1;
    };
    kids_n = n;
    ui.subs = 0;
    ui.bgs = 0;
    for (kids[0..kids_n]) |*k| if (k.runs() and k.here) {
        if (k.info.kind == .bg) ui.bgs += 1 else ui.subs += 1;
    };
}

/// The turn ended.
pub fn clearKids() void {
    kids_n = 0;
    ui.subs = 0;
    ui.bgs = 0;
}

/// Has the child `pid` of ours ended (still to be waited for)?
fn ran(pid: linux.pid_t) bool {
    var si: linux.siginfo_t = std.mem.zeroes(linux.siginfo_t);
    const rc = linux.waitid(.PID, pid, &si, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
    return linux.errno(rc) == .SUCCESS and si.fields.common.first.piduid.pid == pid;
}

fn bgKid(jsonl: []const u8, info: *const agents.Info) void {
    const st = agents.shownState(info);
    const running = st == .running or st == .waiting;
    if (!running and @max(info.since, info.at) < agents.runStart()) return; // it ended before this turn
    const k = kidAt(jsonl) orelse return;
    k.seen = true;
    k.up = true;
    k.info = info.*;
    k.final = if (running) .{} else agents.finalOf(jsonl, true);
}

/// The kid at `path`, a new one with its title read when it was not known. Null: no room.
fn kidAt(path: []const u8) ?*Kid {
    const k = for (kids[0..kids_n]) |*k| {
        if (std.mem.eql(u8, k.path(), path)) break k;
    } else blk: {
        if (kids_n == kids.len or path.len > kids[0].path_b.len) return null;
        const k = &kids[kids_n];
        k.* = .{};
        @memcpy(k.path_b[0..path.len], path);
        k.path_n = path.len;
        kids_n += 1;
        break :blk k;
    };
    if (k.title_n == 0) { // its prompt is in the file a moment after it starts
        var sb: [16384]u8 = undefined;
        k.title_n = agents.titleOf(path, &k.title_b, &sb).len;
        const head = sys.readFile(path, &sb) catch "";
        var db: [4096]u8 = undefined;
        k.here = std.mem.eql(u8, agents.field(head[0 .. std.mem.indexOfScalar(u8, head, '\n') orelse head.len], "cwd", &db), session.start_cwd);
    }
    return k;
}

/// The rows into `b`, each ended by `nl`, at most `max`: a last one says how many more there are. Returns their number.
pub fn kidRows(b: *Buf, w: usize, max: usize, nl: []const u8) usize {
    var total: usize = 0;
    var title_w: usize = 0;
    for (kids[0..kids_n]) |*k| if (k.here) {
        total += 1;
        title_w = @max(title_w, cols(k.title_b[0..k.title_n]));
    };
    if (total == 0 or max < @min(total, 2) or w < 24) return 0;
    title_w = @min(title_w, (w - 4) * 45 / 100);
    const show = if (total > max) max - 1 else total;
    var n: usize = 0;
    // what runs or waits first: what is left out ended, if anything did
    for ([_]bool{ true, false }) |running| for (kids[0..kids_n]) |*k| {
        if (n == show) break;
        if (!k.here or k.runs() != running) continue;
        var o = Out{ .b = b };
        kidRow(&o, k, w, title_w);
        b.add(ui.plain());
        b.add(nl);
        n += 1;
    };
    if (show < total) {
        b.print("{s}   … {d} more · ←{s}{s}", .{ ui.sty(.quiet), total - show, ui.plain(), nl });
        n += 1;
    }
    return n;
}

fn kidRow(o: *Out, k: *const Kid, w: usize, title_w: usize) void {
    var ib: [600]u8 = undefined;
    const l = &k.info;
    const st: agents.State = if (k.runs() and !k.up) .running else k.state();
    const icon: [2][]const u8 = switch (st) {
        .waiting => .{ ui.sty(.you), "?" },
        .done => .{ ui.sty(.ok), "✓" },
        .failed, .timed_out => .{ ui.sty(.bad), "✗" },
        .stopped => .{ ui.sty(.you), "■" },
        else => .{ ui.sty(.live), @import("look.zig").moving("◆") },
    };
    o.text(" ", 1);
    o.sgr(icon[0]);
    o.text(icon[1], 1);
    o.text(" ", 1);
    o.sgr(ui.plain());
    o.sgr(ui.sty(.text));
    o.text(if (k.title_n > 0) k.title_b[0..k.title_n] else "…", title_w);
    o.pad(3 + title_w + 2);
    o.sgr(ui.plain());
    o.sgr(ui.sty(.quiet));
    if (!k.runs()) {
        var row: Row = .{ .parent_n = @intFromBool(l.kind != .bg), .final = k.final };
        return o.text(ended(&row, &ib).detail, w -| o.col);
    }
    if (!k.up) return o.text("starting", w -| o.col);
    var tb: [64]u8 = undefined;
    var qb: [48]u8 = undefined;
    var db: [32]u8 = undefined;
    const time = std.fmt.bufPrint(&tb, " · {s}", .{dur(l.elapsed(), &db)}) catch "";
    const quiet = if (l.quiet() > 0) std.fmt.bufPrint(&qb, " · quiet {s}", .{dur(l.quiet(), &db)}) catch "" else "";
    const doing = if (st == .waiting) std.fmt.bufPrint(&ib, "needs you · ← · wants to {s}", .{l.question()}) catch "needs you · ←" else std.fmt.bufPrint(&ib, "step {d} · {s}", .{ l.step, l.doing() }) catch "";
    if (st == .waiting) o.sgr(ui.sty(.you));
    o.text(doing, w -| (o.col + cols(time) + cols(quiet)));
    o.text(time, w -| o.col);
    if (l.quiet() >= 60) o.sgr(ui.sty(.you));
    o.text(quiet, w -| o.col);
}

// ---- the preview: state, the pending question, the conversation's end ----

var pv_rows = Buf.init(64 << 20);
var pv_rows_width: ?usize = null;
var pv_rows_whole = false;
const shown_entries = 120;
const shown_bytes = 48 << 10;
var pv = Buf.init(8 << 20); // entries: a style byte ('u' you, 'a' the model, 't' a tool), text, 0
var pv_name_b: [72]u8 = undefined;
var pv_name_n: usize = 0;
var pv_size: u64 = 0;

/// Parse the end of the session (the last 512 KB) into preview entries, when it changed.
fn loadPreview(r: *Row) void {
    var pb: [600]u8 = undefined;
    const p = r.path(&pb);
    var st: linux.Statx = undefined;
    var zb: [600]u8 = undefined;
    const size: u64 = if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, p), 0, .{ .SIZE = true }, &st)) == .SUCCESS) st.size else 0;
    if (std.mem.eql(u8, pv_name_b[0..pv_name_n], r.name()) and size == pv_size) return;
    @memcpy(pv_name_b[0..r.name_n], r.name());
    pv_name_n = r.name_n;
    pv_size = size;
    pv.reset();
    pv_rows_width = null;
    last_tool_at = 0;
    past_n = 0;
    past_open = false;
    const keep: u64 = 512 << 10;
    const from = size -| keep;
    var raw = Buf.init(keep + 4096);
    defer raw.free();
    const f = sys.open(p, .{ .CLOEXEC = true }, 0) catch return;
    defer sys.close(f);
    const dst = raw.extend(@intCast(size - from));
    var got: usize = 0;
    while (got < dst.len) {
        const n = sys.check(linux.pread(f, dst[got..].ptr, dst.len - got, @intCast(from + got))) catch break;
        if (n == 0) break;
        got += n;
    }
    var text = dst[0..session.masked(dst[0..got])]; // written before redaction, or with it off
    if (from > 0) text = text[(std.mem.indexOfScalar(u8, text, '\n') orelse text.len) -| 0..];
    var it = std.mem.splitScalar(u8, text, '\n');
    var cb: [8192]u8 = undefined;
    while (it.next()) |line| {
        if (pv.len == 0 and std.mem.startsWith(u8, line, "{\"awl\":\"typed\",")) {
            const typed = agents.field(line, "typed", &cb);
            marked.fromFile(cb[0..typed.len]);
            var said = Buf.init(2 * cb.len);
            defer said.free();
            (marked.Text{ .bytes = cb[0..typed.len] }).addPlain(&said);
            entry('u', said.items());
        }
        if (std.mem.startsWith(u8, line, "{\"awl\":\"tool\",")) callEnded(line);
        if (line.len < 10 or std.mem.startsWith(u8, line, "{\"awl\"")) continue;
        var rb: [16]u8 = undefined;
        const role = agents.field(line, "role", &rb);
        if (std.mem.eql(u8, role, "user")) {
            const c = agents.field(line, "content", &cb);
            // with an image the content is a list of parts: the text part says what was asked
            entry('u', if (c.len > 0) c else agents.field(line, "text", &cb));
        } else if (std.mem.eql(u8, role, "assistant")) {
            const c = agents.field(line, "content", &cb);
            if (std.mem.trim(u8, c, " \n").len > 0) entry('a', c);
            var rest = line[(std.mem.indexOf(u8, line, "\"tool_calls\":[") orelse continue)..];
            while (std.mem.indexOf(u8, rest, "\"name\":\"")) |ni| {
                var nb: [40]u8 = undefined;
                const name = agents.unquote(rest[ni + 8 ..], &nb);
                const id = if (std.mem.lastIndexOf(u8, rest[0..ni], "\"id\":\"")) |i| idHash(rest[i..]) else 0;
                rest = rest[ni + 8 ..];
                var ab = Buf.init(rest.len + 1);
                defer ab.free();
                const args = if (std.mem.indexOf(u8, rest, "\"arguments\":\"")) |ai| agents.unquote(rest[ai + 13 ..], ab.extend(rest.len)) else "";
                var sb: [4096]u8 = undefined;
                var s: []const u8 = "";
                for ([_][]const u8{ "command", "path", "pattern" }) |k| {
                    s = agents.field(args, k, &sb);
                    if (s.len > 0) break;
                } else for ([_][]const u8{ "path", "command" }) |k| {
                    s = tools.argByAlias(args, k, &sb);
                    if (s.len > 0) break;
                }
                var rel: [sb.len * 2]u8 = undefined; // paths under the session's folder read as relative
                const whole = s;
                const n_rel = if (r.cwd_n > 1) std.mem.replace(u8, whole, r.cwd(), ".", &rel) else 0;
                const shown = if (n_rel > 0) rel[0 .. whole.len - n_rel * r.cwd_n + n_rel] else whole;
                const tidy = if (std.mem.startsWith(u8, shown, "./")) shown[2..] else shown;
                toolEntry(name, tidy, id);
                if (std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write")) changeEntry(tidy, args);
            }
        }
    }
}

var last_tool_at: usize = 0;
const PastCall = struct { id: u64, state: @FieldType(ui.Past, "state") = .open, exit: usize = 0, ms: ?u64 = null, times: usize = 1 };
var past: [2048]PastCall = undefined;
var past_n: usize = 0;
var past_open = false;
const field_end = "\x1f";

fn pastAt(k: usize) *PastCall {
    return &past[k % past.len];
}

fn idHash(s: []const u8) u64 {
    var b: [128]u8 = undefined;
    const id = agents.field(s, "id", &b);
    return if (id.len == 0) 0 else std.hash.Wyhash.hash(1, id);
}

fn callEnded(line: []const u8) void {
    const id = idHash(line);
    if (id == 0) return;
    var i = past_n;
    while (i > past_n -| 64) {
        i -= 1;
        const c = pastAt(i);
        if (c.id != id) continue;
        var b: [16]u8 = undefined;
        const z = agents.field(line, "status", &b);
        const is = std.mem.eql;
        c.exit = @intCast(@max(agents.num(line, "exit"), 0));
        c.ms = @intCast(@max(agents.num(line, "ms"), 0));
        c.state = if (is(u8, z, "ok") or is(u8, z, "background")) (if (c.exit == 0) .ok else .bad) else if (is(u8, z, "refused") or is(u8, z, "declined") or is(u8, z, "skipped") or is(u8, z, "cut")) .no else .bad;
        return;
    }
}

fn toolEntry(name: []const u8, text: []const u8, id: u64) void {
    if (past_open) {
        const prev = pv.items()[last_tool_at + 1 ..];
        if (prev.len == name.len + 1 + text.len + 1 and std.mem.startsWith(u8, prev, name) and std.mem.eql(u8, prev[name.len + 1 .. prev.len - 1], text)) {
            const c = pastAt(past_n - 1);
            c.* = .{ .id = id, .times = c.times + 1 };
            return;
        }
    }
    last_tool_at = pv.len;
    pv.byte('t');
    addField(name);
    pv.add(field_end);
    addField(text);
    pv.byte(0);
    pastAt(past_n).* = .{ .id = id };
    past_n += 1;
    past_open = true;
}

fn addField(s: []const u8) void {
    const from = pv.len;
    pv.add(s);
    for (pv.items()[from..]) |*c| if (c.* == 0 or c.* == field_end[0]) {
        c.* = ' ';
    };
}

fn changeEntry(path: []const u8, args: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Edit = struct { old_string: []const u8 = "", new_string: []const u8 = "", old: []const u8 = "", new: []const u8 = "" };
    const opts = std.json.ParseOptions{ .ignore_unknown_fields = true };
    const p = std.json.parseFromSliceLeaky(struct { content: ?[]const u8 = null, old_string: []const u8 = "", new_string: []const u8 = "", old: []const u8 = "", new: []const u8 = "", edits: []const Edit = &.{} }, a, tools.aliased(args, a), opts) catch return;
    if (p.content) |c| oneChange(path, "", c);
    if (p.old_string.len + p.old.len > 0) oneChange(path, if (p.old_string.len > 0) p.old_string else p.old, if (p.new_string.len > 0) p.new_string else p.new);
    for (p.edits) |x| if (x.old_string.len + x.old.len > 0) oneChange(path, if (x.old_string.len > 0) x.old_string else x.old, if (x.new_string.len > 0) x.new_string else x.new);
}

fn oneChange(path: []const u8, old: []const u8, new: []const u8) void {
    past_open = false;
    pv.byte('d');
    addField(path);
    for ([_][]const u8{ old, new }) |s| {
        pv.add(field_end);
        var b = Buf.init(s.len + 64);
        defer b.free();
        b.add(s);
        if (redact.on) b.truncate(redact.scan(b.items()).len);
        addField(b.items());
    }
    pv.byte(0);
}

fn entry(style: u8, text: []const u8) void {
    past_open = false;
    pv.byte(style);
    const from = pv.len;
    pv.add(text);
    std.mem.replaceScalar(u8, pv.items()[from..], 0, ' ');
    pv.byte(0);
}

const user_mark = "›";

/// Word-wrap `text` to `w` columns; each row goes to `rows_out` as style byte, text, '\n'.
fn wrap(rows_out: *Buf, style: u8, text: []const u8, w: usize, first_prefix: []const u8, prefix: []const u8) void {
    if (w < 8) return;
    var lit = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    var code = false; // between ``` lines: shown as it is
    const S = struct {
        var line = Buf.init(1 << 20);
    };
    while (lit.next()) |l0| {
        var l = std.mem.trimEnd(u8, l0, " \r");
        if (style == 'a') {
            const fence = std.mem.startsWith(u8, std.mem.trimStart(u8, l, " "), "```");
            if (fence) code = !code;
            if (fence or !code) l = stripMd(l);
        }
        S.line.truncate(0);
        _ = fit.addRow(&S.line, l, std.math.maxInt(usize)); // tabs opened from the start of the line
        l = S.line.items();
        if (l.len == 0) {
            if (!first) {
                rows_out.byte(style);
                rows_out.byte('\n');
            }
            continue;
        }
        while (l.len > 0) {
            const pre = if (first) first_prefix else prefix;
            first = false;
            const room = w -| cols(pre);
            var take = cutCols(l, room);
            if (take.len < l.len) { // break at the last space
                if (std.mem.lastIndexOfScalar(u8, take, ' ')) |sp| if (sp > take.len / 3 and std.mem.trimStart(u8, take[0..sp], " ").len > 0) {
                    take = take[0..sp];
                };
            }
            rows_out.byte(style);
            rows_out.add(pre);
            const text_at = std.mem.indexOfNone(u8, take, " ") orelse take.len;
            if (style == 'a' and std.mem.startsWith(u8, take[text_at..], user_mark)) {
                rows_out.add(take[0..text_at]);
                rows_out.byte('>');
                rows_out.add(take[text_at + user_mark.len ..]);
            } else rows_out.add(take);
            rows_out.byte('\n');
            l = std.mem.trimStart(u8, l[take.len..], " ");
        }
    }
}

/// Markdown markers that read as noise in a preview: **, `, leading #s.
fn stripMd(l: []const u8) []const u8 {
    const S = struct {
        var b: [8192]u8 = undefined;
    };
    var s = l;
    while (s.len > 0 and s[0] == '#') s = s[1..];
    s = if (s.len < l.len and s.len > 0 and s[0] == ' ') std.mem.trimStart(u8, s, " ") else l; // a heading, not "#206"
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < S.b.len) : (i += 1) {
        if (s[i] == '`') continue;
        if (s[i] == '*' and i + 1 < s.len and s[i + 1] == '*') {
            i += 1;
            continue;
        }
        S.b[n] = s[i];
        n += 1;
    }
    return S.b[0..n];
}

fn preview(r: *Row, x: usize, y: usize, w: usize, h: usize) void {
    q_drawn = 0;
    q_over = false;
    if (w < 16 or h < 3) return;
    var rb = Buf.init(64 << 20); // rows: style byte, text, '\n'
    defer rb.free();
    var lb: [600]u8 = undefined;
    const lk = look(r, &lb);
    // head: the title, then state, model, folder, age
    wrap(&rb, 'T', shownTitle(r), w, "", "");
    var hb: [4096]u8 = undefined;
    var tb: [4096]u8 = undefined;
    var ab: [16]u8 = undefined;
    var mb: [1200]u8 = undefined;
    const meta = std.fmt.bufPrint(&mb, "{s} {s} · {s} · {s} · {s}", .{ lk.icon, lk.word, if (r.model().len > 0) r.model() else "?", tailPath(ui.homeShort(r.cwd(), &hb), 36, &tb), if (watchable(r)) dur(r.live.elapsed(), &ab) else ago(sys.wallSec() - r.mtime, &ab) }) catch "";
    wrap(&rb, 'S', meta, w, "", "  ");
    if (r.fork_n > 0) wrap(&rb, 'S', r.fork(), w, "  ", "  ");
    if (waits(r)) {
        var pb: [600]u8 = undefined;
        const q = agents.readQuestion(r.path(&pb), &q_mem);
        var qb = Buf.init(q.len * 16 + 4096);
        defer qb.free();
        var tagged = Buf.init(qb.cap * 2 + 64);
        defer tagged.free();
        _ = ui.askRows(&qb, q, w);
        var plain = std.mem.splitScalar(u8, std.mem.trimEnd(u8, qb.items(), "\n"), '\n');
        while (plain.next()) |l| {
            tagged.byte('Q');
            tagged.add(l);
            tagged.byte('\n');
        }
        if (agents.readExchange(r.path(&pb), &why_mem)) |it| exchangeRows(&why_rows, it, w) else why_rows.reset();
        const n = std.mem.count(u8, tagged.items(), "\n") + std.mem.count(u8, why_rows.items(), "\n");
        const head = std.mem.count(u8, rb.items(), "\n") + 2;
        const fits = head + n + 2 <= h;
        rb.add("_\nQ? wants to\n");
        q_over = zoom and !fits;
        if (q_over) rb.reset(); // all the room for the question
        const room = @min(n, if (fits) n else (if (zoom) h else h -| head) -| 1);
        q_top = if (q_over) @min(q_top, n - room) else 0;
        var k: usize = 0;
        for ([_][]const u8{ tagged.items(), why_rows.items() }) |rows_| {
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rows_, "\n"), '\n');
            while (it.next()) |l| {
                if (rows_.len == 0) break;
                if (k >= q_top and k < q_top + room) {
                    rb.add(l);
                    rb.byte('\n');
                }
                k += 1;
            }
        }
        if (fits) {
            wrap(&rb, 'q', if (r.live.explains) "y allow · d deny · e ask about it" else "y allow · d deny", w, "  ", "  ");
        } else if (zoom) {
            rb.print("q  rows {d}–{d} of {d} · PgUp/PgDn\n", .{ q_top + 1, q_top + room, n });
        } else rb.print("q  … {d} more rows: space shows them\n", .{n - room});
        if (q.len > 0 and (fits or zoom)) q_drawn = std.hash.Wyhash.hash(1, q);
        const seen = if (q_drawn != 0) std.hash.Wyhash.hash(q_drawn, why_rows.items()) else 0;
        if (seen != 0 and seen != q_last) {
            q_last = seen;
            q_opened = sys.nowNs();
        }
    } else if (lk.detail.len > 0 and !isThis(r) and lk.color.ptr != ui.muted().ptr) {
        wrap(&rb, 'S', lk.detail, w, "  ", "  ");
        if (watchable(r) and r.live.quiet() > 0) {
            var db: [32]u8 = undefined;
            var qb: [80]u8 = undefined;
            wrap(&rb, 'q', std.fmt.bufPrint(&qb, "nothing new for {s}", .{dur(r.live.quiet(), &db)}) catch "", w, "  ", "  ");
        }
    }
    if (lk.color.ptr == ui.muted().ptr) wrap(&rb, 'S', lastTurn(r, &lb), w, "  ", "  ");
    factRows(&rb, r, w);
    if (r.has_live and r.live.kind == .bg and !r.live.alive and !std.mem.eql(u8, lk.word, "done")) { // what it printed
        var pb: [600]u8 = undefined;
        var sb: [600]u8 = undefined;
        var fb: [700]u8 = undefined;
        wrap(&rb, 'S', std.fmt.bufPrint(&fb, "log: {s}", .{ui.homeShort(agents.sidecar(r.path(&pb), ".log", &sb), &hb)}) catch "", w, "  ", "    ");
    }
    rb.add("_\n");
    // the conversation's end
    loadPreview(r);
    paint(rb.items(), previewRows(w), x, y, w, h);
}

fn factRows(b: *Buf, r: *const Row, w: usize) void {
    const f = factsOf(r);
    var sb: [400]u8 = undefined;
    var tb: [100]u8 = undefined;
    const l = &r.live;
    const running = r.has_live and l.alive and l.state == .running;
    if (running and f.item.n > 0) wrap(b, 'S', std.fmt.bufPrint(&sb, "step {d} · {s}", .{ l.step, l.doing() }) catch "", w, "  ", "  ");
    if (f.plus + f.minus > 0) {
        const files = if (r.has_live and l.changed > 0) std.fmt.bufPrint(&tb, " in {d} file{s}", .{ l.changed, if (l.changed == 1) "" else "s" }) catch "" else "";
        wrap(b, 'S', std.fmt.bufPrint(&sb, "+{d} −{d}{s}", .{ f.plus, f.minus, files }) catch "", w, "  ", "  ");
    }
    if (f.branch.n > 0) wrap(b, 'S', std.fmt.bufPrint(&sb, "branch {s}", .{f.branch.get()}) catch "", w, "  ", "    ");
    if (f.ctx > 0 and f.ctx_of > 0) {
        wrap(b, 'S', std.fmt.bufPrint(&sb, "context {d}% ({d}k of {d}k)", .{ f.ctx * 100 / f.ctx_of, f.ctx / 1000, f.ctx_of / 1000 }) catch "", w, "  ", "  ");
    }
    if (f.pr.n > 0) wrap(b, 'S', f.pr.get(), w, "  ", "    ");
}

fn exchangeRows(b: *Buf, x: agents.Exchange, w: usize) void {
    b.reset();
    for ([_][]const u8{ "you asked", switch (x.by) {
        .nobody_yet => "asking the model…",
        .model => "the model says (not checked by awl)",
        .awl => "no answer",
    } }, [_][]const u8{ x.asked, x.said }) |who, s| {
        wrap(b, 'S', who, w, "  ", "  ");
        if (s.len == 0) continue;
        var t = Buf.init(s.len * 16 + 64);
        defer t.free();
        ui.spell(&t, s);
        wrap(b, 'b', t.items(), w, "  │ ", "  │ ");
    }
}

fn previewRows(w: usize) []const u8 {
    const cv = &pv_rows;
    if (pv_rows_width == w and (pv_rows_whole or !zoom)) return cv.items();
    pv_rows_width = w;
    pv_rows_whole = true;
    cv.reset();
    const plain = !ui.color or w < 24;
    var one = Buf.init(64 << 20);
    defer one.free();
    var it = std.mem.splitScalar(u8, pv.items(), 0);
    var prev: u8 = 0;
    var no: usize = 0;
    var left = std.mem.count(u8, pv.items(), "\x00");
    while (it.next()) |e| {
        if (e.len == 0) continue;
        const st = e[0];
        left -= 1;
        if (!zoom and left >= shown_entries and it.rest().len > shown_bytes) {
            no += @intFromBool(st == 't');
            pv_rows_whole = false;
            continue;
        }
        const t = e[1..];
        const apart = if (plain) st == 'u' else st == 'u' or st == 'a' or st == 't' and prev != 't';
        if (apart and prev != 0) cv.add("_\n");
        one.truncate(0);
        switch (st) {
            'u' => wrap(cv, 'u', cutLines(t, 8), w, user_mark ++ " ", "  "),
            'a' => if (plain) wrap(cv, 'a', t, w, "", "") else {
                ui.pastReply(&one, t, w + 1);
                styledRows(cv, one.items(), w);
            },
            'd' => {
                if (plain or no + past.len <= past_n or pastAt(no - 1).state != .ok) continue;
                var parts = std.mem.splitScalar(u8, t, field_end[0]);
                const path = parts.next() orelse continue;
                const old = parts.next() orelse continue;
                ui.pastChange(&one, path, old, parts.next() orelse continue, w + 1);
                styledRows(cv, one.items(), w);
            },
            else => {
                const c = if (no + past.len < past_n) PastCall{ .id = 0 } else pastAt(no).*;
                no += 1;
                const cut = std.mem.indexOfScalar(u8, t, field_end[0]) orelse t.len;
                const text = t[@min(cut + 1, t.len)..];
                if (plain) {
                    one.print("{s} {s}", .{ t[0..cut], text });
                    if (c.times > 1) one.print("  ×{d}", .{c.times});
                    cv.add("t  ▸ ");
                    cv.add(short(one.items(), w -| 4));
                    cv.byte('\n');
                } else {
                    ui.pastCall(&one, .{ .name = t[0..cut], .text = text, .state = c.state, .exit = c.exit, .ms = c.ms, .times = c.times }, w + 1);
                    styledRows(cv, one.items(), w);
                }
            },
        }
        prev = st;
    }
    if (pv.len == 0) wrap(cv, 't', "(nothing yet)", w, "", "");
    return cv.items();
}

fn styledRows(b: *Buf, s: []const u8, w: usize) void {
    var laid = Buf.init(64 << 20);
    defer laid.free();
    var whole = std.mem.splitScalar(u8, std.mem.trimEnd(u8, s, "\n"), '\n');
    while (whole.next()) |l| {
        if (lay.colsOf(l) > w) _ = lay.lay(&laid, l, .{ .w = w }) else laid.add(l);
        laid.byte('\n');
    }
    const link_at = "\x1b]8;;";
    var style = lay.Style{};
    var link: []const u8 = "";
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, laid.items(), "\n"), '\n');
    while (it.next()) |l| {
        b.byte('r');
        b.add(link);
        b.add(style.b[0..style.n]);
        var lead = true;
        var i: usize = 0;
        while (i < l.len) {
            var n: usize = 1;
            if (l[i] == 0x1b) {
                n = @max(fit.escape(l, i), 1);
                const seq = l[i..][0..n];
                if (std.mem.startsWith(u8, seq, link_at)) link = if (seq.len > link_at.len + 2) seq else "";
                if (std.mem.startsWith(u8, seq, "\x1b[")) style.set(seq);
            } else if (l[i] != ' ' and lead) {
                lead = false;
                if (std.mem.startsWith(u8, l[i..], user_mark)) {
                    b.byte('>');
                    i += user_mark.len;
                    continue;
                }
            }
            b.add(l[i..][0..n]);
            i += n;
        }
        if (link.len > 0) b.add(link_at ++ "\x1b\\");
        b.add("\x1b[0m\n");
    }
}

/// Show the rows of `head`, then as much of the end of `body` as fits (`scroll` rows further up).
fn paint(head: []const u8, body: []const u8, x: usize, y: usize, w: usize, h: usize) void {
    const b = &frame;
    const head_rows = std.mem.count(u8, head, "\n");
    const total = std.mem.count(u8, body, "\n");
    const room = h -| @min(head_rows, h);
    const max_scroll = total -| room;
    if (scroll > max_scroll) scroll = max_scroll;
    const first = total -| room -| scroll;
    var row: usize = 0;
    var hit = std.mem.splitScalar(u8, head, '\n');
    while (hit.next()) |l| {
        if (l.len == 0 or row >= h) continue;
        pvRow(b, x, y + row, w, l);
        row += 1;
    }
    var cit = std.mem.splitScalar(u8, body, '\n');
    var k: usize = 0;
    while (cit.next()) |l| : (k += 1) {
        if (l.len == 0 or k < first or row >= h) continue;
        pvRow(b, x, y + row, w, l);
        row += 1;
    }
    if (scroll > 0 and h > 0) { // a mark that newer lines are below
        b.print("\x1b[{d};{d}H{s}↓ {d} more{s}", .{ y + h - 1, x + w -| 10, ui.muted(), scroll, ui.plain() });
    }
}

fn pvRow(b: *Buf, x: usize, y: usize, w: usize, l: []const u8) void {
    b.print("\x1b[{d};{d}H", .{ y, x + 1 });
    var o = Out{ .b = b, .col = 0 };
    const st = l[0];
    const t = l[1..];
    switch (st) {
        'T' => {
            o.sgr(ui.fg());
            o.sgr(bold());
        },
        'S', 't' => o.sgr(ui.muted()),
        'Q', 'q' => o.sgr(ui.yellow()),
        'u' => {
            if (std.mem.startsWith(u8, t, user_mark ++ " ")) {
                o.sgr(ui.accent());
                o.text(user_mark ++ " ", 2);
                o.sgr(ui.fg());
                o.sgr(bold());
                o.text(t[4..], w -| 2);
                o.sgr(ui.plain());
                return;
            }
            o.sgr(ui.fg());
            o.sgr(bold());
        },
        '_' => return,
        'r' => return b.add(t),
        else => o.sgr(ui.fg()),
    }
    o.text(t, w);
    o.sgr(ui.plain());
}

/// The first `n` lines of `s`.
fn cutLines(s: []const u8, n: usize) []const u8 {
    var i: usize = 0;
    var k: usize = 0;
    while (i < s.len) : (i += 1) if (s[i] == '\n') {
        k += 1;
        if (k == n) return s[0..i];
    };
    return s;
}

test "kidRows: slow, stuck and failed look different; what does not fit is counted" {
    const t = std.testing;
    const names = [_][]const u8{ "read the scheduler", "list the tests", "check the docs", "one more" };
    for (names, 0..) |name, i| {
        const k = &kids[i];
        k.* = .{ .here = true, .up = true, .title_n = name.len };
        @memcpy(k.title_b[0..name.len], name);
        k.info = .{ .alive = true, .kind = .sub, .state = .running, .step = 3, .at = sys.wallSec(), .secs = 41, .doing_n = 14 };
        @memcpy(k.info.doing_b[0..14], "bash make test");
    }
    kids[1].info.at -= 75;
    kids[2].final = .{ .state = .failed, .why_n = 4 };
    @memcpy(kids[2].final.why_b[0..4], "boom");
    kids_n = 4;
    defer kids_n = 0;
    var b = Buf.init(1 << 16);
    defer b.free();
    try t.expectEqual(@as(usize, 4), kidRows(&b, 80, 4, "\n"));
    try t.expectEqualStrings(" ◆ read the scheduler  step 3 · bash make test · 41s\n" ++
        " ◆ list the tests      step 3 · bash make test · 1m 56s · quiet 1m 15s\n" ++
        " ◆ one more            step 3 · bash make test · 41s\n" ++
        " ✗ check the docs      failed: boom\n", b.items());
    b.reset(); // narrow: the action is cut, the times stay
    _ = kidRows(&b, 55, 4, "\n");
    try t.expect(std.mem.indexOf(u8, b.items(), " ◆ list the tests      step 3 … · 1m 56s · quiet 1m 15s\n") != null);
    b.reset();
    try t.expectEqual(@as(usize, 2), kidRows(&b, 80, 2, "\n"));
    try t.expect(std.mem.endsWith(u8, b.items(), "\n   … 3 more · ←\n"));
    b.reset(); // a window too short for a row and the count of the rest: the timer line has the number
    try t.expectEqual(@as(usize, 0), kidRows(&b, 80, 1, "\n"));
}

fn listText(b: *Buf, w: usize, h: usize) []const u8 {
    b.reset();
    var o = Out{ .b = b };
    scrollToSelected(h);
    var used: usize = 0;
    for (top..n_lines) |li| {
        const tall = if (lines[li].header != 0) li > top else height(li) == 2;
        used += if (tall) 2 else 1;
        if (used > h) break;
        if (tall and lines[li].header != 0) b.byte('\n');
        o.col = 0;
        listLine(&o, li, w);
        b.byte('\n');
        if (!tall or lines[li].header != 0) continue;
        o.col = 0;
        detailLine(&o, li, w);
        b.byte('\n');
    }
    return b.items();
}

fn testRow(i: usize, name: []const u8, title: []const u8) *Row {
    const all = @as([*]Row, @ptrCast(@alignCast(rows_mem.items().ptr)))[0..max_rows];
    const r = &all[i];
    r.* = .{ .name_n = name.len, .title_n = title.len, .mtime = test_now - 7200, .size = 1 };
    @memcpy(r.name_b[0..name.len], name);
    @memcpy(r.title_b[0..title.len], title);
    rows = all[0 .. i + 1];
    return r;
}

fn setText(t: anytype, s: []const u8) void {
    @memcpy(t.b[0..s.len], s);
    t.n = s.len;
}

fn setKept(r: *const Row, kept: agents.Kept) void {
    const name = @max(std.hash.Wyhash.hash(0, r.name()), 1);
    remembered[name % remembered.len] = .{ .name = name, .size = r.size, .kept = kept };
}

const test_now = 1_800_000_000;

fn startRows() void {
    @import("fake.zig").setClock(test_now);
    _ = rows_mem.extend(max_rows * @sizeOf(Row));
    this_name = "";
    filter_n = 0;
    top = 0;
}

fn endRows() void {
    rows_mem.free();
    rows = &.{};
    n_lines = 0;
    sel = 0;
    top = 0;
    remembered = @splat(.{});
}

test "a session's second row: how far, what changed and its pull request; a narrow list drops the lines first" {
    const t = std.testing;
    startRows();
    defer endRows();
    var b = Buf.init(1 << 16);
    defer b.free();
    var r = testRow(0, "a.jsonl", "port the parser");
    r.has_live = true;
    r.live = .{ .alive = true, .kind = .bg, .state = .waiting, .at = test_now, .secs = 252, .ask_n = 15 };
    @memcpy(r.live.ask_b[0..15], "run a command: ");
    r.live.facts = .{ .known = true, .plus = 104, .minus = 4, .done = 4, .of = 7 };
    setText(&r.live.facts.item, "add the tests");
    setText(&r.live.facts.pr, "https://github.com/o/r/pull/528");
    r = testRow(1, "b.jsonl", "README stats section");
    setKept(r, .{ .facts = .{ .known = true, .plus = 31, .minus = 2, .done = 2, .of = 3 }, .last = .{ .state = .done, .ms = 580_000 } });
    r = testRow(2, "c.jsonl", "from an older awl");
    setKept(r, .{});
    rebuild();
    try t.expectEqualStrings(
        \\   NEEDS YOU
        \\ ▌ ? port the parser                                4m 12s
        \\     wants to run a command:                +104 −4 · #528
        \\
        \\   SESSIONS
        \\   ○ README stats section                               2h
        \\     last turn 9m 40s · 2 of 3                      +31 −2
        \\   ○ from an older awl                                  2h
        \\
    , listText(&b, 60, 40));
    rows[0].live.state = .running;
    rebuild();
    for ([_]struct { usize, []const u8 }{
        .{ 60, "     4 of 7 · add the tests                 +104 −4 · #528\n" },
        .{ 34, "     4 of 7 · add the tes…  #528\n" },
        .{ 24, "     4 of 7 · add the…\n" },
    }) |c| {
        const got = listText(&b, c[0], 40);
        errdefer std.debug.print("{d}:\n{s}", .{ c[0], got });
        try t.expect(std.mem.indexOf(u8, got, c[1]) != null);
    }
}

test "the list scrolls by rows: the selected session is whole in it, whatever stands above" {
    const t = std.testing;
    startRows();
    defer endRows();
    var b = Buf.init(1 << 16);
    defer b.free();
    var names: [30][8]u8 = undefined;
    for (&names, 0..) |*n, i| {
        const name = try std.fmt.bufPrint(n, "s{d:0>2}", .{i});
        const r = testRow(i, name, name);
        r.mtime -= @intCast(i);
        setKept(r, .{ .last = .{ .state = if (i % 3 == 0) .idle else .done, .ms = 1000 } });
    }
    selectName(names[0][0..3]);
    rebuild();
    for ([_]isize{ 1, -1 }) |way| for (0..29) |_| {
        move(way);
        for ([_]usize{ 5, 9, 14 }) |h| {
            const got = listText(&b, 60, h);
            errdefer std.debug.print("{s} of {d}:\n{s}", .{ sel_name_b[0..sel_name_n], h, got });
            const at = std.mem.indexOf(u8, got, " ▌ ") orelse return error.TestNotShown;
            try t.expect(std.mem.count(u8, got[at..], "\n") >= height(sel));
        }
    };
    try t.expectEqual(@as(usize, 0), top);
}

test "a job's output: no key, whole or cut, and a long progress bar keeps its last frame" {
    const t = std.testing;
    const secret = "sk-" ++ "proj-" ++ "A1b2C3d4E5f6G7h8J9k0" ** 2;
    const was = redact.on;
    redact.on = true;
    defer redact.on = was;
    var b = Buf.init(1 << 20);
    defer b.free();
    const show = struct {
        fn f(x: *Buf, cut: bool, growing: bool) []const u8 {
            return tools.liveText(x.items(), if (cut) lost else 0, growing);
        }
    }.f;
    b.add("\x1b[1ma\x1b[0m " ++ secret ++ " b\n");
    try t.expectEqualStrings("a [REDACTED] b\n", show(&b, false, false));
    b.reset();
    b.add("ready\ntoken " ++ secret[0..15]); // being written: too short yet to look like a key
    try t.expectEqualStrings("ready\ntoken ", show(&b, false, true));
    b.reset();
    b.add("ready\n-----BEGIN RSA " ++ "PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n"); // its first line, too little to know it by
    try t.expectEqualStrings("ready\n", show(&b, false, true));
    b.reset();
    b.add(secret[20..] ++ "\n"); // its start is before what was read
    for (0..3000) |i| b.print("line {d}\n", .{i});
    const s = show(&b, true, false);
    try t.expect(std.mem.indexOf(u8, s, secret[20..]) == null and std.mem.startsWith(u8, s, "line ") and std.mem.endsWith(u8, s, "\nline 2999\n"));
    b.reset();
    b.add(secret[20..]);
    for (0..3000) |i| b.print("\rget {d}", .{i});
    try t.expectEqualStrings("get 2999", show(&b, true, false));
    b.reset();
    b.add(secret[20..]); // one long line without an end: nothing is safe to show
    try t.expectEqualStrings("", show(&b, true, false));
}

test "wrap: code keeps its indentation and its marks" {
    var b = Buf.init(1 << 16);
    defer b.free();
    wrap(&b, 'a', "## Fix **it**\n```c\n#include <a.h>\n    x = `y` ** 2;\n\tz\n```\n- a\n  - b\n#206", 40, "", "");
    try std.testing.expectEqualStrings("aFix it\nac\na#include <a.h>\na    x = `y` ** 2;\na        z\na\na- a\na  - b\na#206\n", b.items());
}

test "the preview of a session written with a key in it withholds the key" {
    const t = std.testing;
    const was = redact.on;
    redact.on = true;
    defer redact.on = was;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-pv-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    session.setMeta("m", "/w");
    session.create(session.start_meta);
    defer {
        var zb: [600]u8 = undefined;
        _ = linux.unlink(sys.z(&zb, session.path));
        session.close();
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&eb, "{s}{s}", .{ root, sub }) catch ""));
    }
    session.append("{\"role\":\"user\",\"content\":\"why does sk-" ++ "proj-" ++ "A1b2C3d4E5f6G7h8J9k0" ** 2 ++ " fail\"}\n");
    var r = Row{};
    const name = std.fs.path.basename(session.path);
    @memcpy(r.name_b[0..name.len], name);
    r.name_n = name.len;
    loadPreview(&r);
    defer pv.reset();
    try t.expectEqualStrings("uwhy does [REDACTED] fail\x00", pv.items());
    var es: [1]session.Entry = undefined; // what /resume lists
    const l = session.list("/w", &es);
    try t.expectEqual(@as(usize, 1), l.len);
    try t.expectEqualStrings("why does [REDACTED] fail", l[0].prompt());
    // a name that the title's end cuts inside the key
    var ob: [160]u8 = undefined;
    var sb: [512]u8 = undefined;
    _ = agents.putSidecar(session.path, ".title", "a" ** 140 ++ " sk-" ++ "proj-" ++ "A1b2C3d4E5f6G7h8J9k0" ** 2);
    defer _ = agents.putSidecar(session.path, ".title", "");
    try t.expectEqualStrings("a" ** 140 ++ " [REDACTED]", agents.titleOf(session.path, &ob, &sb));
}

test "the preview of a prompt whose message is not in view withholds a key right behind a pasted slash" {
    const t = std.testing;
    const was = redact.on;
    redact.on = true;
    defer redact.on = was;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-pt-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    session.setMeta("m", "/w");
    session.create(session.start_meta);
    defer {
        var zb: [600]u8 = undefined;
        _ = linux.unlink(sys.z(&zb, session.path));
        session.close();
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&eb, "{s}{s}", .{ root, sub }) catch ""));
    }
    session.append("{\"awl\":\"typed\",\"t\":\"\",\"typed\":\"see \\u001fgh" ++ "p_" ++ "Ab1" ** 12 ++ " \\u001fx\"}");
    var r = Row{};
    const name = std.fs.path.basename(session.path);
    @memcpy(r.name_b[0..name.len], name);
    r.name_n = name.len;
    loadPreview(&r);
    defer pv.reset();
    try t.expectEqualStrings("usee /[REDACTED] /x\x00", pv.items());
}

test "a status file seen before its first line is read again once it has one" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-first-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    session.setMeta("m", session.start_cwd);
    session.create(session.start_meta);
    session.append("{\"role\":\"user\",\"content\":\"look around\"}\n");
    var lb: [600]u8 = undefined;
    const live = agents.sidecar(session.path, ".live", &lb);
    defer {
        var zb: [600]u8 = undefined;
        for ([_][]const u8{ session.path, live }) |p| _ = linux.unlink(sys.z(&zb, p));
        session.close();
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&eb, "{s}{s}", .{ root, sub }) catch ""));
    }
    startWatch();
    defer stopWatch();
    const f = try sys.open(live, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600);
    defer sys.close(f);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(f, 2)));
    last_scan = sys.nowNs();
    last_live = last_scan;
    refresh();
    defer rows_mem.free();
    try t.expectEqual(@as(usize, 1), rows.len);
    try t.expect(!rows[0].has_live);
    try sys.writeAll(f, "{\"pid\":1,\"kind\":\"sub\",\"state\":\"running\",\"step\":1,\"doing\":\"\"}\n");
    refresh();
    try t.expect(rows[0].has_live and watchable(&rows[0]));
    last_scan = sys.nowNs();
    last_live = last_scan;
    const scanned = last_scan;
    const size = rows[0].size;
    session.append("{\"role\":\"assistant\",\"content\":\"looking\"}\n");
    const second_step = "{\"pid\":1,\"kind\":\"sub\",\"state\":\"running\",\"step\":2,";
    _ = linux.pwrite(f, second_step, second_step.len, 0);
    refresh();
    try t.expect(rows[0].size > size);
    try t.expectEqual(@as(u32, 2), rows[0].live.step);
    try t.expectEqual(scanned, last_scan);
    var ob: [600]u8 = undefined;
    const other = try std.fmt.bufPrint(&ob, "{s}/awl/sessions/20200101-000000-1.jsonl", .{root});
    const o = try sys.open(other, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600);
    defer sys.close(o);
    var oz: [600]u8 = undefined;
    defer _ = linux.unlink(sys.z(&oz, other));
    try sys.writeAll(o, "{\"awl\":\"1\",\"cwd\":\"/another\"}\n");
    refresh();
    try t.expect(last_scan > scanned);
    const learned = last_scan;
    try sys.writeAll(o, "{\"role\":\"user\",\"content\":\"theirs\"}\n");
    refresh();
    try t.expectEqual(learned, last_scan);
    try t.expectEqual(@as(usize, 1), rows.len);
    agents.forgetForeign();
    try sys.writeAll(o, "\n");
    refresh();
    try t.expect(last_scan > learned);
    var tb: [600]u8 = undefined;
    var tz: [600]u8 = undefined;
    const ours = try std.fmt.bufPrint(&tb, "{s}.new", .{other});
    const n = try sys.open(ours, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600);
    var first_b: [1000]u8 = undefined;
    try sys.writeAll(n, try std.fmt.bufPrint(&first_b, "{{\"awl\":\"1\",\"cwd\":\"{s}\"}}\n", .{session.start_cwd}));
    try sys.writeAll(n, "{\"role\":\"user\",\"content\":\"now ours\"}\n");
    sys.close(n);
    _ = try sys.check(linux.rename(sys.z(&tz, ours), sys.z(&oz, other)));
    refresh();
    try t.expectEqual(@as(usize, 2), rows.len);
}

test "the preview's rows are kept between frames, and made again for another width or a longer session" {
    const t = std.testing;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-pvrows-{d}", .{linux.getpid()});
    const saved = sys.envp;
    defer sys.envp = saved;
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    session.setMeta("m", "/w");
    session.create(session.start_meta);
    defer {
        var zb: [600]u8 = undefined;
        _ = linux.unlink(sys.z(&zb, session.path));
        session.close();
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&eb, "{s}{s}", .{ root, sub }) catch ""));
        pv.reset();
        pv_rows.reset();
        pv_rows_width = null;
        pv_name_n = 0;
    }
    var r: Row = .{};
    const nm = std.fs.path.basename(session.path);
    r.name_n = nm.len;
    @memcpy(r.name_b[0..nm.len], nm);
    session.append("{\"role\":\"assistant\",\"content\":\"one two three\"}\n");
    loadPreview(&r);
    try t.expectEqualStrings("aone two three\n", previewRows(40));
    pv_rows.truncate(4);
    loadPreview(&r);
    try t.expectEqualStrings("aone", previewRows(40));
    try t.expectEqualStrings("aone two\nathree\n", previewRows(10));
    session.append("{\"role\":\"assistant\",\"content\":\"four\"}\n");
    loadPreview(&r);
    try t.expectEqualStrings("aone two\nathree\nafour\n", previewRows(10));
}

test "a session file with a name longer than any in the list is not selected in it" {
    selectName("n" ** 72);
    try std.testing.expectEqualStrings("n" ** 72, sel_name_b[0..sel_name_n]);
    selectName("n" ** 100 ++ ".jsonl");
    try std.testing.expectEqual(@as(usize, 0), sel_name_n);
}

test "a deleted session's title is said whole when its tabs and accents show as more bytes than a title has" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-del-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    session.setMeta("m", session.start_cwd);
    session.create(session.start_meta);
    var pb: [600]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "{s}", .{session.path});
    session.close();
    defer {
        var zb: [600]u8 = undefined;
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&eb, "{s}{s}", .{ root, sub }) catch ""));
    }
    const title = "a\tb\tc\td\te" ++ "\u{301}" ** 70;
    _ = agents.putSidecar(p, ".title", title);
    selectName(std.fs.path.basename(p));
    sel_job = 0;
    rescan();
    defer rows_mem.free();
    try t.expectEqual(@as(usize, 1), rows.len);
    try t.expectEqualStrings(title, selected().?.title());
    askDelete(selected().?);
    _ = inputKey(.{ .char = 'y' });
    try t.expect(!sys.exists(p));
    try t.expectEqualStrings("deleted “a       b       c       d       e" ++ "\u{301}" ** 70 ++ "”", flash_b[0..flash_n]);
}

test "y deletes the session the question was about, or nothing" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-ask-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    session.setMeta("m", session.start_cwd);
    session.create(session.start_meta);
    var pb: [600]u8 = undefined;
    const kept = try std.fmt.bufPrint(&pb, "{s}", .{session.path});
    session.close();
    defer {
        agents.remove(kept);
        var zb: [600]u8 = undefined;
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&eb, "{s}{s}", .{ root, sub }) catch ""));
    }
    _ = agents.putSidecar(kept, ".title", "kept");
    selectName(std.fs.path.basename(kept));
    sel_job = 0;
    rescan();
    defer rows_mem.free();
    try t.expectEqual(@as(usize, 1), rows.len);
    askDelete(selected().?);
    const gone_from_the_list = &asked_delete_b[0];
    gone_from_the_list.* ^= 1;
    _ = inputKey(.{ .char = 'y' });
    try t.expect(sys.exists(kept));
    try t.expectEqualStrings("that session is no longer in the list: nothing deleted", flash_b[0..flash_n]);
    askDelete(selected().?);
    const was = this_name;
    defer this_name = was;
    this_name = std.fs.path.basename(kept);
    _ = inputKey(.{ .char = 'y' });
    try t.expect(sys.exists(kept));
    try t.expectEqualStrings("in use: stop it first", flash_b[0..flash_n]);
}

fn expectPreview(want: []const u8, w: usize) !void {
    pv_rows_width = null;
    var b = Buf.init(1 << 20);
    defer b.free();
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, previewRows(w), "\n"), '\n');
    while (it.next()) |l| {
        try std.testing.expect(l[0] != 'r' or lay.colsOf(l) <= w + 1);
        var i: usize = 1;
        while (i < l.len) {
            const n = fit.escape(l, i);
            if (n == 0) b.byte(l[i]);
            i += @max(n, 1);
        }
        b.byte('\n');
    }
    try std.testing.expectEqualStrings(want, b.items());
}

test "the preview shows calls, changes and replies as the normal window does, each row within the pane" {
    ui.color = true;
    defer {
        ui.color = false;
        pv.reset();
        pv_rows.reset();
        pv_rows_width = null;
        past_n = 0;
        past_open = false;
    }
    pv.reset();
    past_n = 0;
    entry('u', "fix it");
    toolEntry("bash", "make test", 1);
    toolEntry("bash", "make test", idHash("\"id\":\"c2\""));
    toolEntry("edit", "a.zig", 3);
    changeEntry("a.zig", "{\"path\":\"a.zig\",\"old_string\":\"const a = 1;\",\"new_string\":\"const a = 2;\"}");
    toolEntry("edit", "b.zig", 4);
    changeEntry("b.zig", "{\"path\":\"b.zig\",\"edits\":[{\"old_string\":\"x\",\"new_string\":\"y\"}]}");
    entry('a', "## Done\n\nThe **tests** pass, `a` is 2:\n```zig\nconst a = 2;\n```\n› not yours");
    callEnded("{\"awl\":\"tool\",\"ms\":20,\"tool\":\"bash\",\"id\":\"c2\",\"status\":\"failed\",\"exit\":2}");
    pastAt(1).state = .ok;
    pastAt(2).state = .no;
    try expectPreview("› fix it\n\n ✗ run      make test      exit 2 · ×2\n ✓ edit     a.zig\n    - const a = 1;\n    + const a = 2;\n\n ■ edit     b.zig              not run\n\n ● Done\n\n   The tests pass, a is 2:\n     const a = 2;\n   > not yours\n", 38);
    try std.testing.expect(std.mem.indexOf(u8, pv_rows.items(), @import("look.zig").on(.keyword, .none, .{})) != null);
    try expectPreview("› fix it\n\n ✗ run      make test\n     exit 2 · ×2\n ✓ edit     a.zig\n    - const a = 1;\n    + const a = 2;\n\n ■ edit     b.zig  not run\n\n ● Done\n\n   The tests pass, a is 2:\n     const a = 2;\n   > not yours\n", 26);
}

test "the preview shows all of a word that is longer than the pane" {
    ui.color = true;
    defer {
        ui.color = false;
        pv.reset();
        pv_rows.reset();
        pv_rows_width = null;
    }
    pv.reset();
    const link = "https://example.org/" ++ "part/" ** 20 ++ "end";
    entry('a', "See " ++ link ++ " for it.");
    for ([_]usize{ 24, 44, 90 }) |w| {
        pv_rows_width = null;
        var b = Buf.init(1 << 16);
        defer b.free();
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, previewRows(w), "\n"), '\n');
        while (it.next()) |l| {
            try std.testing.expect(lay.colsOf(l[1..]) <= w);
            var i: usize = 1;
            while (i < l.len) {
                const n = fit.escape(l, i);
                if (n == 0 and l[i] != ' ') b.byte(l[i]);
                i += @max(n, 1);
            }
        }
        try std.testing.expect(std.mem.endsWith(u8, b.items(), "See" ++ link ++ "forit."));
    }
    pv.reset();
    entry('a', "See [the page](" ++ link ++ ") for it.");
    try expectPreview(" ● See the page for it.\n", 44);
}

test "wrap breaks at spaces and keeps prefixes" {
    var b = Buf.init(4096);
    defer b.free();
    wrap(&b, 'a', "one two three four five", 12, "", "");
    try std.testing.expectEqualStrings("aone two\nathree four\nafive\n", b.items());
    b.reset();
    wrap(&b, 'u', "fix the failing test", 12, "› ", "  ");
    try std.testing.expectEqualStrings("u› fix the\nu  failing\nu  test\n", b.items());
}

test "Out.text makes control characters harmless" {
    var b = Buf.init(4096);
    defer b.free();
    var o = Out{ .b = &b };
    o.text("a\x1b]52;c;x\x07b\xc2\x9bc", 40);
    try std.testing.expect(std.mem.indexOfScalar(u8, b.items(), 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, b.items(), 0x07) == null);
    try std.testing.expect(std.mem.indexOf(u8, b.items(), "\xc2\x9b") == null);
    b.reset();
    o = Out{ .b = &b };
    o.text("abcdefgh", 5);
    try std.testing.expectEqualStrings("abcd…", b.items());
    try std.testing.expectEqual(@as(usize, 5), o.col);
}
