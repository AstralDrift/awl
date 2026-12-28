const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const agents = @import("agents.zig");
const session = @import("session.zig");
const Buf = @import("buf.zig").Buf;

pub const max_bytes = 32 << 10;
pub const extension = ".plan.md";
pub const approved_mark = "The user approved the plan";
pub const edited_mark = "\n\nThe plan as the user edited it, which is the one to follow:\n";

const on_disk_blanks = " \t\r\n";

pub fn filePath(buf: []u8) ?[:0]const u8 {
    if (session.fd < 0 or session.path.len == 0) return null;
    var pb: [600]u8 = undefined;
    const p = agents.sidecar(session.path, extension, &pb);
    if (p.len == 0) return null;
    return std.fmt.bufPrintZ(buf, "{s}", .{p}) catch null;
}

pub fn keep(plan: []const u8) bool {
    var pb: [600]u8 = undefined;
    if (filePath(&pb) == null) return false;
    const with_newline = std.mem.concat(std.heap.page_allocator, u8, &.{ plan, "\n" }) catch return false;
    defer std.heap.page_allocator.free(with_newline);
    return agents.putSidecar(session.path, extension, with_newline);
}

pub const Kept = enum { read, none, empty, too_long };

pub fn readKept(out: *Buf) Kept {
    var pb: [600]u8 = undefined;
    const p = filePath(&pb) orelse return .none;
    const f = sys.open(p, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch return .none;
    defer sys.close(f);
    var whole: [max_bytes + 2]u8 = undefined;
    const n = sys.fill(f, &whole) catch return .none;
    const plan = std.mem.trim(u8, whole[0..n], on_disk_blanks);
    if (plan.len == 0) return .empty;
    if (n == whole.len or plan.len > max_bytes) return .too_long;
    out.reset();
    out.add(plan);
    return .read;
}

pub fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, a, on_disk_blanks), std.mem.trim(u8, b, on_disk_blanks));
}

pub fn title(plan: []const u8) []const u8 {
    const text = std.mem.trim(u8, plan, on_disk_blanks);
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    return std.mem.trim(u8, line, "# \t\r");
}

pub fn sayApproved(out: *Buf, asks_each_time: bool, edited: ?[]const u8) void {
    out.add(approved_mark);
    out.add(if (asks_each_time) ". Plan mode is off: you may change files and run commands, and each one asks the user. Carry the plan out now." else ". Plan mode is off: you may change files and run commands. Carry the plan out now.");
    const plan = edited orelse return;
    out.add(edited_mark);
    out.add(plan);
}

pub fn wasApproved(result: []const u8) bool {
    return std.mem.startsWith(u8, result, approved_mark);
}

pub fn editedIn(result: []const u8) ?[]const u8 {
    const at = (std.mem.indexOf(u8, result, edited_mark) orelse return null) + edited_mark.len;
    const plan = result[at..];
    const last = std.mem.lastIndexOfScalar(u8, plan, '\n') orelse return plan;
    return if (std.mem.startsWith(u8, plan[last + 1 ..], "[time ")) plan[0..last] else plan;
}

pub fn head(plan: []const u8, most: usize) []const u8 {
    if (plan.len <= most) return plan;
    if (std.mem.lastIndexOfScalar(u8, plan[0..most], '\n')) |line_end| if (line_end > most / 2) return plan[0..line_end];
    var n = most;
    while (n > 0 and (plan[n] & 0xC0) == 0x80) n -= 1;
    return plan[0..n];
}

pub fn sayAgain(out: *Buf, plan_mode_on: bool, words: []const u8) void {
    out.add("The user did not approve the plan.");
    if (plan_mode_on) out.add(" Plan mode stays on.");
    if (words.len == 0) return out.add(" They did not say why: ask with the question tool what to change, or look further, then call propose_plan again.");
    out.add(" They want this changed; work it in and call propose_plan again with the whole plan:\n");
    out.add(words);
}
