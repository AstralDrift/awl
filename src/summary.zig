//! AWL_SUMMARY=<path>: when a -p run ends, one JSON object saying what happened, for programs
//! that run awl (docs/embedding.md, "Run summary"). Off unless set: nothing is recorded and
//! the buffers below are never touched.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;

pub const version = 1;

pub var path: ?[]const u8 = null;
pub var steps: usize = 0; // model replies received

const Tool = struct { name: [32]u8, len: usize, calls: usize };
var tool_mem = Buf.init(@sizeOf(Tool) << 16);
var cmds = Buf.init(64 << 20); // the "commands" array's entries, comma-separated
var err_b: [1024]u8 = undefined; // the sandbox's (main.zig sandboxGate) runs to about 800
var err_n: usize = 0;

/// How one bash call ended, set by tools.zig as the call runs (not_run unless it started).
pub const Ran = union(enum) { not_run, exited: u32, timed_out, interrupted, background: usize };
pub var ran: Ran = .not_run;
/// The next call is AWL_PLAN step N of the bash call before it (agent.zig sets it, call clears it).
pub var then_step: usize = 0;

pub fn on() bool {
    return path != null;
}

/// The last error awl reported (ui.err), kept for "error" (and --output-format json's).
pub fn noteError(comptime f: []const u8, a: anytype) void {
    err_n = if (std.fmt.bufPrint(&err_b, f, a)) |m| m.len else |_| err_b.len;
}

pub fn lastError() []const u8 {
    return err_b[0..err_n];
}

/// One tool call and its result, as the model got it.
pub fn call(name: []const u8, args: []const u8, result: []const u8) void {
    const step = then_step;
    then_step = 0;
    if (!on()) return;
    count(name);
    if (!std.mem.eql(u8, name, "bash")) return;
    if (cmds.len > 0) cmds.byte(',');
    cmds.add("{\"command\":");
    const parsed = std.json.parseFromSlice(struct { command: ?[]const u8 = null, cmd: ?[]const u8 = null, script: ?[]const u8 = null }, std.heap.page_allocator, args, .{ .ignore_unknown_fields = true }) catch null;
    defer if (parsed) |p| p.deinit();
    const cmd_v: ?[]const u8 = if (parsed) |p| p.value.command orelse p.value.cmd orelse p.value.script else null; // awl takes cmd and script too
    if (cmd_v) |x| bufm.str(&cmds, x) else cmds.add("null");
    if (step > 0) cmds.print(",\"then\":{d}", .{step});
    switch (ran) {
        .exited => |c| cmds.print(",\"exit\":{d}}}", .{c}),
        .timed_out => cmds.add(",\"timed_out\":true}"),
        .interrupted => cmds.add(",\"interrupted\":true}"),
        .background => |j| cmds.print(",\"background\":{d}}}", .{j}),
        .not_run => {
            cmds.add(",\"not_run\":");
            bufm.str(&cmds, notRunReason(result));
            cmds.byte('}');
        },
    }
    ran = .not_run;
}

fn tools() []Tool {
    return @alignCast(std.mem.bytesAsSlice(Tool, tool_mem.items()));
}

fn count(name: []const u8) void {
    const k = @min(name.len, 32);
    for (tools()) |*x| if (std.mem.eql(u8, x.name[0..x.len], name[0..k])) {
        x.calls += 1;
        return;
    };
    var new = Tool{ .name = undefined, .len = k, .calls = 1 };
    @memcpy(new.name[0..k], name[0..k]);
    tool_mem.add(std.mem.asBytes(&new));
}

fn toolCalls(o: *Buf) void {
    o.byte('{');
    for (tools(), 0..) |*x, i| {
        if (i > 0) o.byte(',');
        bufm.str(o, x.name[0..x.len]);
        o.print(":{d}", .{x.calls});
    }
    o.byte('}');
}

test "tool_calls: every name has its own count, cut at 32 bytes" {
    var o = Buf.init(1 << 16);
    defer o.free();
    var want = Buf.init(1 << 16);
    defer want.free();
    tool_mem.reset();
    defer tool_mem.reset();
    for (0..2) |_| for (0..20) |i| {
        var b: [8]u8 = undefined;
        count(try std.fmt.bufPrint(&b, "tool{d}", .{i}));
    };
    count("n" ** 32 ++ "one");
    count("n" ** 32 ++ "two");
    toolCalls(&o);
    want.byte('{');
    for (0..20) |i| want.print("\"tool{d}\":2,", .{i});
    want.print("\"{s}\":2}}", .{"n" ** 32});
    try std.testing.expectEqualStrings(want.items(), o.items());
}

/// Why a bash call did not run, from the result the model got (one of the refusals in
/// docs/embedding.md, "Tool results"): one line, at most 300 bytes.
fn notRunReason(result: []const u8) []const u8 {
    const first = result[0 .. std.mem.indexOfScalar(u8, result, '\n') orelse result.len];
    if (first.len <= 300) return first;
    var n: usize = 300; // cut at a UTF-8 boundary
    while (n > 0 and first[n] & 0xC0 == 0x80) n -= 1;
    return first[0..n];
}

test "notRunReason: first line, at most 300 bytes, whole code points" {
    try std.testing.expectEqualStrings("not run: AWL_NETWORK=off: x", notRunReason("not run: AWL_NETWORK=off: x\nmore"));
    try std.testing.expectEqualStrings("", notRunReason(""));
    var long: [310]u8 = undefined;
    @memset(&long, 'a');
    try std.testing.expectEqual(@as(usize, 300), notRunReason(&long).len);
    const s = "é" ** 150 ++ "z"; // 300 bytes of é, then a byte that does not fit
    try std.testing.expectEqualStrings("é" ** 150, notRunReason(s));
    const s2 = "a" ** 299 ++ "é"; // é straddles byte 300: dropped whole
    try std.testing.expectEqualStrings("a" ** 299, notRunReason(s2));
}

pub const Status = enum { done, step_limit, deadline, budget, error_, cancelled };

/// Write the summary (temp file, then rename, so a reader never sees half of it). A failure
/// to write is ignored: the run's own exit status stands.
pub fn write(status: Status, exit: u8, session: []const u8, files: anytype, awl: []const u8) void {
    const p = path orelse return;
    var o = Buf.init(cmds.len + 6 * tool_mem.len + 64 * 1024);
    defer o.free();
    o.print("{{\"version\":{d},\"awl\":", .{version});
    bufm.str(&o, awl);
    o.add(",\"status\":\"");
    o.add(if (status == .error_) "error" else @tagName(status));
    o.print("\",\"exit\":{d},\"steps\":{d},\"tool_calls\":", .{ exit, steps });
    toolCalls(&o);
    o.add(",\"commands\":[");
    o.add(cmds.items());
    o.add("],\"files_written\":[");
    for (0..files.n) |i| {
        if (i > 0) o.byte(',');
        bufm.str(&o, files.buf[i][0..files.len[i]]);
    }
    o.add("],\"session\":");
    bufm.str(&o, session);
    if (status == .error_) {
        o.add(",\"error\":");
        bufm.str(&o, err_b[0..err_n]);
    }
    o.add("}\n");

    var z: [4200]u8 = undefined;
    if (!put(p, o.items())) _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&z, p), 0);
}

fn put(p: []const u8, text: []const u8) bool {
    var tb: [4200]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tb, "{s}.tmp{d}", .{ p, linux.getpid() }) catch return false;
    var z1: [4200]u8 = undefined;
    var z2: [4200]u8 = undefined;
    // Created fresh, never through a link: the summary may sit in a folder the model's commands
    // can write, where "<path>.tmp<pid>" could be planted as a link to another file.
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&z1, tmp), 0);
    const fd = sys.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600) catch return false;
    const whole = sys.written(fd, text) == text.len;
    sys.close(fd);
    const in_place = whole and linux.errno(linux.renameat(linux.AT.FDCWD, sys.z(&z1, tmp), linux.AT.FDCWD, sys.z(&z2, p))) == .SUCCESS;
    if (!in_place) _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&z1, tmp), 0);
    return in_place;
}
