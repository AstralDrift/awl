const std = @import("std");
const Buf = @import("buf.zig").Buf;
const fit = @import("fit.zig");
const look = @import("look.zig");

pub const margin = 3;
pub const quote = 5;
const object = 12;
pub const time_cols = 7;
pub const near = 80;

pub fn measure(w: usize) usize {
    return @min(w -| 1, 103);
}

pub const Part = struct { s: []const u8, role: look.Role = .quiet, bold: bool = false };
pub const Row = struct {
    mark: []const u8 = "·",
    role: look.Role = .quiet,
    verb: []const u8 = "",
    verb_role: look.Role = .quiet,
    text: []const u8 = "",
    text_role: look.Role = .text,
    italic: bool = false,
    more: []const u8 = "",
    result: []const Part = &.{},
    ms: ?u64 = null,
    clock: bool = false,
    keep: bool = false,
    color: bool = true,
};

fn sgr(b: *Buf, r: Row, role: look.Role, st: look.Style) void {
    if (r.color) b.add(look.on(role, .none, st));
}

pub fn row(b: *Buf, r: Row, w: usize) void {
    var tb: [16]u8 = undefined;
    const time = if (r.ms) |ms| (if (r.clock) clock(&tb, ms / 1000) else secs(&tb, ms)) else "";
    var res: usize = 0;
    for (r.result) |p| res += fit.cols(p.s);
    const left = object + @as(usize, if (r.verb.len > 8) r.verb.len - 8 else 0);
    const more = fit.cols(r.more);
    const needs = left + fit.cols(r.text) + (if (more > 0) more + 14 else 2) + res + 2 + time_cols;
    const m = if (needs <= near) @min(measure(w), near) else @min(w -| 1, @max(needs, measure(w)));
    const end = m -| time_cols;
    const show_time = m >= left + 20 + time_cols;
    const res_end = if (show_time) end else m;
    const show_res = res > 0 and (res_end >= left + res + 2 + @as(usize, if (r.keep) 4 else 12) or res_end >= left + res + 2 + fit.cols(r.text));
    const room = @max((if (show_res) res_end - res - 2 else if (show_time and time.len > 0) end else m) -| left, 1);

    b.byte(' ');
    sgr(b, r, r.role, .{ .bold = r.role == .bad });
    b.add(r.mark);
    sgr(b, r, r.verb_role, .{ .bold = r.verb_role == .live });
    b.byte(' ');
    _ = fit.addRow(b, r.verb, std.math.maxInt(usize));
    var col = margin + fit.cols(r.verb);
    while (col < left) : (col += 1) b.byte(' ');
    sgr(b, r, r.text_role, .{ .italic = r.italic });
    const text_room = if (more > 0 and room > more + 12) room - more - 2 else room;
    col += fit.addRow(b, r.text, text_room);
    if (more > 0 and room > more + 12) {
        sgr(b, r, .quiet, .{});
        b.add("  ");
        b.add(r.more);
        col += 2 + more;
    }
    if (show_res) {
        if (r.color) b.add("\x1b[0m");
        while (col < res_end - res) : (col += 1) b.byte(' ');
        for (r.result) |p| {
            sgr(b, r, p.role, .{ .bold = p.bold });
            _ = fit.addRow(b, p.s, std.math.maxInt(usize));
        }
        col += res;
    }
    if (show_time and time.len > 0) {
        sgr(b, r, .quiet, .{});
        while (col + time.len < m) : (col += 1) b.byte(' ');
        b.add(time);
    }
    if (r.color) b.add("\x1b[0m");
}

pub fn clock(b: []u8, s: u64) []const u8 {
    if (s == 0) return "";
    return if (s < 60) std.fmt.bufPrint(b, "{d}s", .{s}) catch "" else secs(b, s * 1000);
}

pub fn secs(b: []u8, ms: u64) []const u8 {
    if (ms < 50) return "";
    if (ms < 59_950) return std.fmt.bufPrint(b, "{d}.{d}s", .{ (ms + 50) / 1000, (ms + 50) % 1000 / 100 }) catch "";
    const s = (ms + 500) / 1000;
    if (s < 3600) return std.fmt.bufPrint(b, "{d}m{d:0>2}s", .{ s / 60, s % 60 }) catch "";
    return std.fmt.bufPrint(b, "{d}h{d:0>2}m", .{ s / 3600, s % 3600 / 60 }) catch "";
}

pub fn firstLine(s0: []const u8) struct { []const u8, usize } {
    const s = std.mem.trim(u8, s0, " \t\r\n");
    const e = std.mem.indexOfScalar(u8, s, '\n') orelse return .{ s, 0 };
    return .{ std.mem.trimEnd(u8, s[0..e], " \r"), std.mem.count(u8, s[e..], "\n") };
}

pub fn isSearch(cmd: []const u8) bool {
    if (std.mem.indexOfAny(u8, cmd, ";|&<>`\n") != null or std.mem.indexOf(u8, cmd, "$(") != null) return false;
    const w = cmd[0 .. std.mem.indexOfScalar(u8, cmd, ' ') orelse cmd.len];
    for ([_][]const u8{ "rg", "grep", "find", "fd", "ls" }) |x| if (std.mem.eql(u8, w, x)) return std.mem.indexOf(u8, cmd, " -exec") == null and std.mem.indexOf(u8, cmd, " -delete") == null;
    return false;
}

fn names(l: []const u8) bool {
    if (std.mem.startsWith(u8, l, "E  ")) return true;
    for ([_][]const u8{ "error", "fail", "panic", "exception", "fatal", "not found", "no such", "denied", "cannot", "undefined", "refused", "unexpected" }) |x| {
        if (std.ascii.indexOfIgnoreCase(l, x) != null) return true;
    }
    return false;
}

pub fn matter(body: []const u8, out: *[6]usize) []usize {
    var n: usize = 0;
    var i: usize = 0;
    var last: ?usize = null;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| : (i += 1) {
        if (std.mem.trim(u8, l, " \t\r").len == 0) continue;
        last = i;
        if (n < 5 and names(l)) {
            out[n] = i;
            n += 1;
        }
    }
    if (n > 0) {
        if (last.? != out[n - 1]) {
            out[n] = last.?;
            n += 1;
        }
        return out[0..n];
    }
    const end = if (last) |x| x + 1 else return out[0..0];
    for (end -| 6..end) |k| {
        out[n] = k;
        n += 1;
    }
    return out[0..n];
}

const tt = std.testing;

test "a row: columns, the measure, what gives way when it is narrow" {
    var b = Buf.init(1 << 12);
    defer b.free();
    const r = Row{ .mark = "✓", .verb = "run", .text = "make wheel", .result = &.{.{ .s = "215 lines" }}, .ms = 14200, .color = false };
    row(&b, r, 60);
    try tt.expectEqualStrings(" ✓ run      make wheel" ++ " " ** 21 ++ "215 lines  14.2s", b.items());
    try tt.expectEqual(@as(usize, 59), fit.cols(b.items()));
    b.truncate(0);
    row(&b, r, 200);
    try tt.expectEqual(@as(usize, 80), fit.cols(b.items()));
    b.truncate(0);
    row(&b, .{ .verb = "run", .text = "word " ** 16, .ms = 14200, .color = false }, 200);
    try tt.expectEqual(@as(usize, 103), fit.cols(b.items()));
    b.truncate(0);
    row(&b, .{ .verb = "run", .text = "word " ** 30 ++ "end", .ms = 14200, .color = false }, 200);
    try tt.expectEqualStrings(" · run      " ++ "word " ** 30 ++ "end      14.2s", b.items());
    b.truncate(0);
    row(&b, .{ .verb = "run", .text = "word " ** 60, .ms = 14200, .color = false }, 200);
    try tt.expect(fit.cols(b.items()) == 199 and std.mem.indexOf(u8, b.items(), "…") != null);
    b.truncate(0);
    row(&b, r, 30);
    try tt.expectEqualStrings(" ✓ run      make wheel", b.items());
    b.truncate(0);
    row(&b, .{ .mark = "✓", .verb = "run", .text = "漢字" ** 20, .result = r.result, .ms = 100, .color = false }, 60);
    try tt.expect(std.mem.indexOf(u8, b.items(), "…") != null and fit.cols(b.items()) == 59);
}

test "times, searches, the lines that matter" {
    var tb: [16]u8 = undefined;
    try tt.expectEqualStrings("", secs(&tb, 20));
    try tt.expectEqualStrings("0.6s", secs(&tb, 580));
    try tt.expectEqualStrings("2m05s", secs(&tb, 125_000));
    try tt.expect(isSearch("rg -n foo src") and !isSearch("rg foo | wc -l") and !isSearch("rgx") and !isSearch("find . -delete"));
    var ib: [6]usize = undefined;
    try tt.expectEqualSlices(usize, &.{ 1, 3 }, matter("collected 3\nE  ValueError: x\n\n1 failed in 0.4s\n", &ib));
    try tt.expectEqualSlices(usize, &.{ 2, 3, 4, 5, 6, 7 }, matter("0\n1\n2\n3\n4\n5\n6\n7\n", &ib));
    try tt.expectEqual(@as(usize, 0), matter("\n\n", &ib).len);
}
