const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const ui = @import("ui.zig");
const agents = @import("agents.zig");
const dash = @import("dash.zig");
const session = @import("session.zig");
const tools = @import("tools.zig");
const fit = @import("fit.zig");
const ledger = @import("ledger.zig");
const redact = @import("redact.zig");
const Buf = @import("buf.zig").Buf;
const JobView = tools.JobView;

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
    fn title(k: *const Kid) []const u8 {
        return k.title_b[0..k.title_n];
    }
    fn state(k: *const Kid) agents.State {
        return if (k.final.state != .idle) k.final.state else if (!k.up) .running else agents.shownState(&k.info);
    }
    fn runs(k: *const Kid) bool {
        return k.final.state == .idle;
    }
    fn now(k: *const Kid, buf: []u8) []const u8 {
        if (!k.up) return "starting";
        var wb: [200]u8 = undefined;
        var qb: [32]u8 = undefined;
        const raw = k.info.doing();
        @memcpy(wb[0..raw.len], raw);
        const doing = agents.withheld(&wb, wb[0..raw.len]);
        const quiet = k.info.quiet();
        return (if (quiet > 0)
            std.fmt.bufPrint(buf, "quiet {s} · step {d} · {s}", .{ dash.dur(quiet, &qb), k.info.step, doing })
        else
            std.fmt.bufPrint(buf, "step {d} · {s}", .{ k.info.step, doing })) catch "";
    }
    fn howItEnded(k: *const Kid, buf: []u8) []const u8 {
        const as_row: agents.Row = .{ .parent_n = 1, .final = k.final, .has_live = true, .live = k.info };
        return dash.ended(&as_row, buf).detail;
    }
};
var kids: [32]Kid = undefined;
var kids_n: usize = 0;

/// Read the status files again: this awl's subagents, and with `bg` the background agents too.
pub fn poll(bg: bool) void {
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
    ui.subs = 0;
    ui.bgs = 0;
    for (kids[0..kids_n]) |*k| {
        if (!k.seen and k.runs()) k.final = agents.finalOf(k.path(), true);
        if (!k.here or !k.runs()) continue;
        if (k.info.kind == .bg) ui.bgs += 1 else ui.subs += 1;
    }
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
    if (!running and @max(info.since, info.at) < seen_wall) return;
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

const Step = enum { prompt, list, open, inside };
pub var step: Step = .prompt;
var chosen_id: u64 = 0;
var held_rows: usize = 0;
var seen_wall: i64 = 0;
var seen_at: u64 = 0;

const Order = enum { waits, runs, ended };
const Task = struct {
    what: union(enum) { kid: *Kid, job: *const JobView },
    order: Order,
    fn id(t: Task) u64 {
        return switch (t.what) {
            .job => |j| j.id,
            .kid => |k| std.hash.Wyhash.hash(1, k.path()),
        };
    }
};
var jobs_b: [40]JobView = undefined;
var tasks_b: [kids.len + jobs_b.len]Task = undefined;

fn list() []Task {
    var n: usize = 0;
    const jobs = tools.jobViews(&jobs_b);
    for (std.enums.values(Order)) |order| {
        for (kids[0..kids_n]) |*k| {
            const o: Order = if (!k.runs()) .ended else if (k.state() == .waiting) .waits else .runs;
            if (!k.here or o != order) continue;
            tasks_b[n] = .{ .what = .{ .kid = k }, .order = o };
            n += 1;
        }
        for (jobs) |*j| {
            const o: Order = if (j.end == 0) .runs else .ended;
            if (o != order or o == .ended and j.end <= seen_at) continue;
            tasks_b[n] = .{ .what = .{ .job = j }, .order = o };
            n += 1;
        }
    }
    return tasks_b[0..n];
}

pub fn seen() void {
    var n: usize = 0;
    for (kids[0..kids_n]) |*k| if (k.runs()) {
        if (&kids[n] != k) kids[n] = k.*;
        n += 1;
    };
    kids_n = n;
    seen_wall = sys.wallSec();
    seen_at = sys.nowNs();
    held_rows = 0;
    step = .prompt;
}

fn most() usize {
    const h: usize = sys.termRows();
    return if (h < 10 or sys.termCols() < 40) 0 else if (h < 16) 2 else 5;
}

pub fn room() usize {
    return @min(list().len, most());
}

pub fn hint() ?[]const u8 {
    if (room() == 0) return null;
    return switch (step) {
        .prompt => "↓ tasks",
        .list => "Enter opens · Esc back",
        .open, .inside => "Enter goes in · Esc closes",
    };
}

fn chosen(all: []const Task) usize {
    for (all, 0..) |t, i| if (t.id() == chosen_id) return i;
    chosen_id = if (all.len > 0) all[0].id() else 0;
    return 0;
}

pub fn leave() void {
    if (step == .prompt) return;
    step = .prompt;
    held_rows = 0;
}

pub fn key(k: enum { up, down, enter, esc }) bool {
    const all = list();
    if (all.len == 0 or most() == 0) {
        leave();
        return false;
    }
    if (step == .prompt) {
        if (k != .down) return false;
        step = .list;
        chosen_id = all[0].id();
        return true;
    }
    const at = chosen(all);
    switch (k) {
        .up => if (at == 0) leave() else {
            chosen_id = all[at - 1].id();
        },
        .down => chosen_id = all[@min(at + 1, all.len - 1)].id(),
        .enter => step = if (step == .list) .open else .inside,
        .esc => if (step == .list) leave() else {
            step = .list;
        },
    }
    held_rows = 0;
    return true;
}

pub fn goInside() void {
    step = .open;
    const all = list();
    if (all.len == 0) return;
    switch (all[chosen(all)].what) {
        .job => |j| dash.goTo(j.id, ""),
        .kid => |k| dash.goTo(0, std.fs.path.basename(k.path())),
    }
}

pub fn rows(b: *Buf, w: usize, turn_runs: bool) usize {
    const all = list();
    const max = most();
    var n: usize = 0;
    if (all.len > 0 and max > 0) {
        const at = chosen(all);
        const show = if (all.len > max) max - 1 else all.len;
        const from = if (step == .prompt) 0 else (at + 1) -| show;
        for (all[from..][0..show], from..) |t, i| {
            const on_it = step != .prompt and i == at;
            b.byte('\n');
            row(b, t, w, on_it);
            n += 1;
            if (on_it and step != .list) n += summary(b, t, w);
        }
        if (show < all.len) {
            b.print("\n   {s}and {d} more{s}", .{ ui.sty(.quiet), all.len - show, ui.plain() });
            n += 1;
        }
    }
    held_rows = if (turn_runs) @max(held_rows, n) else n;
    for (n..held_rows) |_| b.byte('\n');
    return held_rows;
}

fn row(b: *Buf, t: Task, w: usize, on_it: bool) void {
    var vb: [24]u8 = undefined;
    var db: [1000]u8 = undefined;
    var r = ledger.Row{ .text_role = if (on_it) .strong else .text, .clock = t.order != .ended };
    var part = [1]ledger.Part{.{ .s = "" }};
    const third = @max(w / 3, 14);
    switch (t.what) {
        .job => |j| {
            r.verb = std.fmt.bufPrint(&vb, "job {d}", .{j.id}) catch "job";
            r.text = ledger.firstLine(j.cmd)[0];
            r.ms = ((if (j.end != 0) j.end else sys.nowNs()) -| j.t0) / std.time.ns_per_ms;
            const good = j.code == 0 and !j.stopped;
            if (j.end == 0) part[0].s = dash.jobQuiet(j, &db) else {
                r.mark = if (j.stopped) "■" else if (good) "✓" else "×";
                r.role = if (j.stopped) .you else if (good) .ok else .bad;
                part[0] = .{ .s = if (j.stopped) "you stopped it" else if (j.held) "ended" else std.fmt.bufPrint(&db, "exit {d}", .{j.code}) catch "", .role = if (good) .quiet else r.role };
            }
        },
        .kid => |k| {
            r.verb = if (k.info.kind == .bg) "agent" else "subagent";
            r.text = if (k.title_n > 0) k.title() else "…";
            r.ms = if (k.runs()) @as(u64, k.info.elapsed()) * 1000 else k.final.ms;
            const st = k.state();
            r.mark, r.role = switch (st) {
                .waiting => .{ "?", .you },
                .done => .{ "✓", .ok },
                .stopped => .{ "■", .you },
                .failed, .timed_out => .{ "×", .bad },
                else => .{ "·", .quiet },
            };
            part[0] = .{ .s = switch (st) {
                .waiting => "needs your answer",
                .done => "done",
                .failed, .timed_out, .stopped => fit.row(k.howItEnded(&db), third),
                else => fit.row(k.now(&db), third),
            }, .role = if (st == .done) .quiet else r.role };
        },
    }
    if (t.order == .runs) {
        r.mark = "►";
        r.role = .live;
    }
    if (part[0].s.len > 0) r.result = &part;
    var line = Buf.init(16 << 10);
    defer line.free();
    ledger.row(&line, r, w + 1);
    if (on_it) b.print("{s}▌{s}", .{ ui.sty(.live), ui.plain() }) else b.byte(' ');
    b.add(line.items()[1..]);
}

const Summary = struct {
    b: *Buf,
    w: usize,
    left: usize,

    fn say(s: *Summary, what: []const u8, text: []const u8, max: usize, part: enum { start, end, end_of_prose }) void {
        const text_w = ledger.measure(s.w + 1) -| 14;
        var wrapped = Buf.init(text.len * 2 + (64 << 10));
        defer wrapped.free();
        dash.wrap(&wrapped, if (part == .end_of_prose) 'a' else ' ', std.mem.trim(u8, text, " \n"), text_w, "", "");
        const all = std.mem.trimEnd(u8, wrapped.items(), "\n");
        const total = std.mem.count(u8, all, "\n") + 1;
        const show = @min(total, max, s.left);
        var it = std.mem.splitScalar(u8, all, '\n');
        if (part != .start) for (0..total - show) |_| {
            _ = it.next();
        };
        for (0..show) |i| {
            const l = it.next().?;
            const label = if (i == 0) what else "";
            s.b.print("\n     {s}{s}", .{ ui.sty(.quiet), label });
            for (label.len..9) |_| s.b.byte(' ');
            s.b.add(ui.sty(.text));
            _ = fit.addRow(s.b, if (l.len > 0) l[1..] else l, text_w);
            s.b.add(ui.plain());
        }
        s.left -= show;
    }
};

fn summary(b: *Buf, t: Task, w: usize) usize {
    const max = std.math.clamp(@as(usize, sys.termRows()) / 3, 3, 10);
    var s = Summary{ .b = b, .w = w, .left = max };
    switch (t.what) {
        .job => |j| jobSummary(&s, j),
        .kid => |k| kidSummary(&s, k),
    }
    return max - s.left;
}

fn jobSummary(s: *Summary, j: *const JobView) void {
    var db: [200]u8 = undefined;
    s.say("command", j.cmd, 3, .start);
    s.say(if (j.end == 0) "now" else "ended", dash.jobLook(j, &db).detail, 1, .start);
    const output = dash.jobOutput(j);
    s.say("output", if (output.len > 0) output else "nothing yet", s.left, .end);
}

fn kidSummary(s: *Summary, k: *const Kid) void {
    var db: [1000]u8 = undefined;
    s.say("asked", k.title(), 2, .start);
    if (k.state() == .waiting) {
        const S = struct {
            var question = Buf.init(64 << 20);
        };
        var q = Buf.init(agents.readQuestion(k.path(), &S.question).len + 16);
        defer q.free();
        q.add(S.question.items());
        if (redact.on) q.truncate(redact.scan(q.items()).len);
        s.say("wants to", q.items(), @max(s.left -| 1, 1), .start);
        return s.say("", "Enter shows all of it: there y allows, d denies", 1, .start);
    }
    s.say(if (k.runs()) "now" else "ended", if (k.runs()) k.now(&db) else k.howItEnded(&db), 1, .start);
    var files = Buf.init(64 << 10);
    defer files.free();
    var said: []const u8 = "";
    var it = std.mem.splitScalar(u8, dash.sessionEnd(k.path()), 0);
    while (it.next()) |e| {
        if (std.mem.startsWith(u8, e, "a")) said = e[1..];
        const f = changedFile(e) orelse continue;
        if (std.mem.indexOf(u8, files.items(), f) != null) continue;
        if (files.len > 0) files.add(", ");
        files.add(f);
    }
    if (files.len > 0 and s.left > 1) s.say("changed", files.items(), 1, .start);
    if (said.len > 0) s.say("said", said, s.left, .end_of_prose);
}

fn changedFile(entry: []const u8) ?[]const u8 {
    for ([_][]const u8{ "twrite ", "tedit " }) |x| if (std.mem.startsWith(u8, entry, x)) {
        const f = entry[x.len..];
        return f[0 .. std.mem.indexOf(u8, f, "  ×") orelse f.len];
    };
    return null;
}

test "who waits stands first and says so, then what runs, then what ended" {
    const t = std.testing;
    const titles = [_][]const u8{ "read the scheduler", "list the tests", "check the docs", "fix the notes" };
    for (titles, 0..) |title, i| {
        const k = &kids[i];
        k.* = .{ .here = true, .up = true, .title_n = title.len, .path_n = 1 };
        k.path_b[0] = @intCast('a' + i);
        @memcpy(k.title_b[0..title.len], title);
        k.info = .{ .alive = true, .kind = .sub, .state = .running, .step = 3, .at = sys.wallSec(), .secs = 41, .doing_n = 14 };
        @memcpy(k.info.doing_b[0..14], "bash make test");
    }
    kids[1].info.at -= 75;
    kids[2].final = .{ .state = .failed, .why_n = 4 };
    @memcpy(kids[2].final.why_b[0..4], "boom");
    kids[3].info.kind = .bg;
    kids[3].info.state = .waiting;
    seen();
    kids_n = 4;
    defer kids_n = 0;
    const all = list();
    try t.expectEqual(@as(usize, 4), all.len);
    var b = Buf.init(1 << 16);
    defer b.free();
    const want = [_][2][]const u8{ .{ "fix the notes", "needs your answer" }, .{ "read the scheduler", "step 3 · bash make test" }, .{ "list the tests", "quiet 1m 15s" }, .{ "check the docs", "failed: boom" } };
    for (all, want) |x, two| {
        b.truncate(0);
        row(&b, x, 100, false);
        for (two) |s| if (std.mem.indexOf(u8, b.items(), s) == null) {
            std.debug.print("{s}: not in {s}\n", .{ s, b.items() });
            return error.Missing;
        };
    }
    seen();
    try t.expectEqual(@as(usize, 3), list().len);
}
