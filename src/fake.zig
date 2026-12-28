const std = @import("std");
const root = @import("root");
const http = @import("http.zig");
const Buf = @import("buf.zig").Buf;

pub const on = @import("builtin").is_test;

const Clock = struct { at: ?u64 = null, reads: usize = 0 };
var no_runner: Clock = .{};
const clock = if (on and @hasDecl(root, "clock")) &root.clock else &no_runner;

pub fn nowNs() ?u64 {
    if (clock.at != null) clock.reads += 1;
    return clock.at;
}

pub fn setClock(sec: u64) void {
    clock.at = sec * std.time.ns_per_s;
}

pub fn pass(ms: u64) void {
    clock.at = clock.at.? + ms * std.time.ns_per_ms;
}

pub fn cpuNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.PROCESS_CPUTIME_ID, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub const Request = struct {
    host: []const u8,
    ip: [4]u8,
    tls: bool,
    method: []const u8,
    target: []const u8,
    head: []const u8,
    body: []const u8,

    pub fn header(r: Request, name: []const u8) ?[]const u8 {
        var it = std.mem.splitSequence(u8, r.head, "\r\n");
        while (it.next()) |l| if (l.len > name.len and l[name.len] == ':' and std.ascii.eqlIgnoreCase(l[0..name.len], name)) return std.mem.trim(u8, l[name.len + 1 ..], " ");
        return null;
    }
};

pub const Reply = struct { status: u16 = 200, body: []const u8 = "{}", missing: usize = 0, location: []const u8 = "" };

pub const At = enum { resolve, connect, send, read };

pub const Wire = struct {
    ctx: *anyopaque,
    answer: *const fn (*anyopaque, Request) Reply,
    fails: ?struct { at: At, with: http.Error } = null,
    piece: usize = 1000,
    leads_to: []const [4]u8 = &.{},

    lookups: usize = 0,
    host: []const u8 = "",
    ip: [4]u8 = @splat(0),
    tls: bool = false,
    sent: Buf = Buf.init(1 << 20),
    reply: Buf = Buf.init(64 << 20),
    at: usize = 0,
    answered: bool = false,

    pub fn lookUp(w: *Wire, u: *http.Url) http.Error!void {
        try w.failAt(.resolve);
        if (w.lookups < w.leads_to.len) u.ip = w.leads_to[w.lookups];
        w.lookups += 1;
    }

    pub fn dial(w: *Wire, u: http.Url) http.Error!void {
        try w.failAt(.connect);
        w.host = u.name;
        w.ip = u.ip;
        w.tls = u.tls;
        w.sent.reset();
        w.reply.reset();
        w.at = 0;
        w.answered = false;
    }

    pub fn failAt(w: *const Wire, at: At) http.Error!void {
        if (w.fails) |f| if (f.at == at) return f.with;
    }

    pub fn send(w: *Wire, data: []const u8) http.Error!void {
        try w.failAt(.send);
        w.sent.add(data);
    }

    pub fn read(w: *Wire, to: []u8) http.Error!usize {
        try w.failAt(.read);
        if (!w.answered) w.respond();
        const rest = w.reply.items()[w.at..];
        const n = @min(rest.len, to.len, w.piece);
        @memcpy(to[0..n], rest[0..n]);
        w.at += n;
        return n;
    }

    fn respond(w: *Wire) void {
        w.answered = true;
        const all = w.sent.items();
        const end = std.mem.indexOf(u8, all, "\r\n\r\n") orelse @panic("a request without the end of its head");
        const line = all[0..std.mem.indexOf(u8, all, "\r\n").?];
        var words = std.mem.splitScalar(u8, line, ' ');
        const r = w.answer(w.ctx, .{ .host = w.host, .ip = w.ip, .tls = w.tls, .method = words.next().?, .target = words.next().?, .head = all[line.len..end], .body = all[end + 4 ..] });
        w.reply.print("HTTP/1.1 {d} X\r\nContent-Length: {d}\r\n", .{ r.status, r.body.len + r.missing });
        if (r.location.len > 0) w.reply.print("Location: {s}\r\n", .{r.location});
        w.reply.add("\r\n");
        w.reply.add(r.body);
    }

    fn free(w: *Wire) void {
        w.sent.free();
        w.reply.free();
    }
};

pub var wire: ?Wire = null;

pub fn answerWith(w: Wire) void {
    wire = w;
    watch();
}

fn watch() void {
    if (on and @hasDecl(root, "leftFake")) root.leftFake = &left;
}

fn left() ?[]const u8 {
    if (wire == null and shell == null) return null;
    off();
    return "a fake switched on (defer fake.off())";
}

pub fn damage(r: std.Random, good: []const u8, out: []u8) []const u8 {
    @memcpy(out[0..good.len], good);
    if (r.uintLessThan(u8, 4) == 0) return out[0..r.uintLessThan(usize, good.len)];
    for (0..r.intRangeAtMost(u8, 1, 8)) |_| out[r.uintLessThan(usize, good.len)] = r.int(u8);
    return out[0..good.len];
}

pub const Shell = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, []const u8) Ran,
};
pub const Ran = struct { out: []const u8 = "", err: []const u8 = "", ok: bool = true };
pub var shell: ?Shell = null;

pub fn runWith(s: Shell) void {
    shell = s;
    watch();
}

pub fn off() void {
    if (wire) |*w| w.free();
    wire = null;
    shell = null;
}
