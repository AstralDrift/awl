const std = @import("std");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const agent = @import("agent.zig");
const agents = @import("agents.zig");
const diff = @import("diff.zig");
const progress = @import("progress.zig");
const session = @import("session.zig");
const tools = @import("tools.zig");
const undo = @import("undo.zig");

fn Text(comptime most: usize) type {
    return struct {
        b: [most]u8 = undefined,
        n: usize = 0,
        const Self = @This();

        pub fn get(t: *const Self) []const u8 {
            return t.b[0..t.n];
        }
        fn set(t: *Self, s: []const u8) void {
            t.n = tools.startOf(s, &t.b);
        }
        fn decode(t: *Self, record: []const u8, key: []const u8) void {
            t.n = agents.field(record, key, &t.b).len;
        }
    };
}

pub const Facts = struct {
    known: bool = false,
    plus: u32 = 0,
    minus: u32 = 0,
    done: u32 = 0,
    of: u32 = 0,
    ctx: u64 = 0,
    ctx_of: u64 = 0,
    item: Text(120) = .{},
    branch: Text(120) = .{},
    pr: Text(200) = .{},

    pub fn add(f: *const Facts, b: *Buf, of_run: enum { running, over }) void {
        b.print(",\"plus\":{d},\"minus\":{d}", .{ f.plus, f.minus });
        if (f.of > 0) b.print(",\"plan_done\":{d},\"plan_of\":{d}", .{ f.done, f.of });
        if (f.ctx > 0) b.print(",\"ctx\":{d},\"ctx_of\":{d}", .{ f.ctx, f.ctx_of });
        for ([_][]const u8{ if (of_run == .running) f.item.get() else "", f.branch.get(), f.pr.get() }, [_][]const u8{ "item", "branch", "pr" }) |s, key| if (s.len > 0) {
            b.print(",\"{s}\":", .{key});
            bufm.str(b, s);
        };
    }

    pub fn read(record: []const u8) Facts {
        var f: Facts = .{ .known = std.mem.indexOf(u8, record, ",\"plus\":") != null };
        if (!f.known) return f;
        inline for (.{ "plus", "minus", "done", "of", "ctx", "ctx_of" }, .{ "plus", "minus", "plan_done", "plan_of", "ctx", "ctx_of" }) |name, key| {
            @field(f, name) = std.math.lossyCast(@TypeOf(@field(f, name)), agents.num(record, key));
        }
        f.item.decode(record, "item");
        f.branch.decode(record, "branch");
        f.pr.decode(record, "pr");
        return f;
    }

    pub fn prNumber(f: *const Facts) []const u8 {
        const link = f.pr.get();
        return link[if (std.mem.lastIndexOfScalar(u8, link, '/')) |i| i + 1 else link.len..];
    }
};

const Turn = struct { no: u32, plus: u32, minus: u32 };
const most_turns = 1024;
var turns: [most_turns]Turn = undefined;
var n_turns: usize = 0;
var earlier: Turn = .{ .no = 0, .plus = 0, .minus = 0 };
var mine: Facts = .{};

pub fn begin(from: Facts) void {
    mine = from;
    mine.item.n = 0;
    earlier = .{ .no = 0, .plus = from.plus, .minus = from.minus };
    n_turns = 0;
}

pub fn newRun() void {
    mine.item.n = 0;
    readBranch();
}

pub fn now() *const Facts {
    mine.ctx = agent.ctxTokens();
    mine.ctx_of = agent.ctx_limit;
    return &mine;
}

pub fn edited(old: []const u8, new: []const u8) void {
    if (!agents.enabled) return;
    const c = diff.count(old, new);
    const no = undo.current();
    if (n_turns == 0 or turns[n_turns - 1].no != no) {
        if (n_turns == most_turns) {
            earlier.plus +|= turns[0].plus;
            earlier.minus +|= turns[0].minus;
            std.mem.copyForwards(Turn, turns[0 .. most_turns - 1], turns[1..]);
            n_turns -= 1;
        }
        turns[n_turns] = .{ .no = no, .plus = 0, .minus = 0 };
        n_turns += 1;
    }
    const t = &turns[n_turns - 1];
    t.plus +|= std.math.lossyCast(u32, c.plus);
    t.minus +|= std.math.lossyCast(u32, c.minus);
    sumLines();
}

pub fn undone(newest_left: u32) void {
    while (n_turns > 0 and turns[n_turns - 1].no > newest_left) n_turns -= 1;
    sumLines();
}

fn sumLines() void {
    mine.plus = earlier.plus;
    mine.minus = earlier.minus;
    for (turns[0..n_turns]) |t| {
        mine.plus +|= t.plus;
        mine.minus +|= t.minus;
    }
}

pub fn checklist(result: []const u8) void {
    if (!agents.enabled or !std.mem.startsWith(u8, result, tools.todo_marker)) return;
    var items = Buf.init(result.len + 1);
    defer items.free();
    progress.list(&items, result[tools.todo_marker.len..]);
    const c = progress.counts(items.items());
    mine.done = @intCast(c.finished);
    mine.of = @intCast(c.all);
    mine.item.set(if (progress.current(items.items())) |s| s.text else "");
}

pub fn commandRan(command: []const u8, output: []const u8) void {
    if (!agents.enabled) return;
    if (newPullRequest(command, output)) |link| mine.pr.set(link);
    readBranch();
}

fn readBranch() void {
    var bb: [256]u8 = undefined;
    var cb: [40]u8 = undefined;
    mine.branch.set(if (agent.gitHead(agent.projectRoot(session.start_cwd), &bb, &cb)) |g| g.branch else "");
}

fn newPullRequest(command: []const u8, output: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, command, "pr create") == null and std.mem.indexOf(u8, command, "mr create") == null) return null;
    const scheme = "https://";
    var found: ?[]const u8 = null;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, output, at, scheme)) |i| {
        at = i + scheme.len;
        while (at < output.len and (std.ascii.isAlphanumeric(output[at]) or std.mem.indexOfScalar(u8, "-._/", output[at]) != null)) at += 1;
        if (toNumber(output[i..at])) |link| found = link;
    }
    return found;
}

fn toNumber(link: []const u8) ?[]const u8 {
    for ([_][]const u8{ "/pull/", "/merge_requests/" }) |mark| {
        const from = (std.mem.indexOf(u8, link, mark) orelse continue) + mark.len;
        const digits = std.mem.indexOfNonePos(u8, link, from, "0123456789") orelse link.len;
        const ends = digits == link.len or link[digits] == '/' or link[digits] == '.';
        if (ends and digits > from and digits - from <= 9) return link[0..digits];
    }
    return null;
}
