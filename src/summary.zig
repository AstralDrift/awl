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

var names: [16][32]u8 = undefined; // tool name -> calls; more than 16 names share the last slot
var name_n: [16]u8 = undefined;
var counts: [16]usize = .{0} ** 16;
var n_names: usize = 0;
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

fn count(name: []const u8) void {
    const k = @min(name.len, 32);
    for (0..n_names) |i| if (std.mem.eql(u8, names[i][0..name_n[i]], name[0..k])) {
        counts[i] += 1;
        return;
    };
    const i = @min(n_names, names.len - 1);
    @memcpy(names[i][0..k], name[0..k]);
    name_n[i] = @intCast(k);
    counts[i] += 1;
    n_names = @min(n_names + 1, names.len);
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

pub const Status = enum { done, step_limit, deadline, budget, stuck, error_, cancelled };

/// Write the summary (temp file, then rename, so a reader never sees half of it). A failure
/// to write is ignored: the run's own exit status stands.
pub fn write(status: Status, exit: u8, session: []const u8, files: anytype, awl: []const u8) void {
    const p = path orelse return;
    var o = Buf.init(cmds.len + 64 * 1024);
    defer o.free();
    o.print("{{\"version\":{d},\"awl\":", .{version});
    bufm.str(&o, awl);
    o.add(",\"status\":\"");
    o.add(if (status == .error_) "error" else @tagName(status));
    o.print("\",\"exit\":{d},\"steps\":{d},\"tool_calls\":{{", .{ exit, steps });
    for (0..n_names) |i| {
        if (i > 0) o.byte(',');
        bufm.str(&o, names[i][0..name_n[i]]);
        o.print(":{d}", .{counts[i]});
    }
    o.add("},\"commands\":[");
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
