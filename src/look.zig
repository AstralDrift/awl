const std = @import("std");
const sys = @import("sys.zig");
const vector = @import("vector.zig");

pub const Role = enum {
    text,
    strong,
    quiet,
    faint,
    live,
    ok,
    bad,
    you,
    keyword,
    call,
    type,
    string,
    number,
    comment,
    code,
};
pub const Tint = enum { none, user, add, add_word, del, del_word, ask, ask_head, cap };
pub const Rgb = [3]u8;

pub const Depth = enum { mono, sixteen, full };
pub var mono = false;
pub fn depth() Depth {
    return if (mono) .mono else if (truecolor and bg != null) .full else .sixteen;
}

pub var animate = !@import("builtin").is_test;
const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
pub fn spin(frame_ms: u64) []const u8 {
    return spinner[@intCast(sys.nowNs() / (frame_ms * std.time.ns_per_ms) % spinner.len)];
}
pub fn moving(still: []const u8) []const u8 {
    const every_row_is_sent_again = @import("ui.zig").inTmux();
    return if (animate) spin(if (every_row_is_sent_again) 3 * sys.tick_ms else sys.tick_ms) else still;
}

var truecolor = false;
var bg: ?Rgb = null;
var fg: Rgb = .{ 200, 200, 200 };
const Hue = enum { red, green, yellow, blue, magenta, cyan };
var hues = [6]Rgb{ .{ 224, 90, 100 }, .{ 120, 180, 90 }, .{ 210, 160, 80 }, .{ 90, 140, 230 }, .{ 170, 130, 220 }, .{ 60, 160, 180 } };
var themed = [_]bool{false} ** 6;

pub fn dark() bool {
    return if (bg) |b| lum(b) < 0.18 else true;
}

pub fn theme(name: []const u8, c: Rgb) void {
    const h: Hue = if (std.mem.eql(u8, name, "accent")) .blue else std.meta.stringToEnum(Hue, name) orelse return;
    if (h == .blue and name[0] != 'a') return;
    hues[@intFromEnum(h)] = c;
    themed[@intFromEnum(h)] = true;
}

fn lum(c: Rgb) f32 {
    var l: f32 = 0;
    for (c, [_]f32{ 0.2126, 0.7152, 0.0722 }) |x, w| {
        const v = @as(f32, @floatFromInt(x)) / 255;
        l += w * v * (v * (v * 0.305306011 + 0.682171111) + 0.012522878);
    }
    return l;
}
pub fn contrast(a: Rgb, b: Rgb) f32 {
    const x = lum(a) + 0.05;
    const y = lum(b) + 0.05;
    return @max(x, y) / @min(x, y);
}
fn mix(a: Rgb, b: Rgb, t: u32) Rgb {
    var o: Rgb = undefined;
    for (&o, a, b) |*x, p, q| x.* = @intCast((@as(u32, p) * (256 - t) + @as(u32, q) * t) >> 8);
    return o;
}
fn toward(c: Rgb, back: Rgb, want: f32) Rgb {
    const end: Rgb = @splat(if (lum(back) < 0.18) 255 else 0);
    var t: u32 = 0;
    while (t < 256) : (t += 8) {
        const m = mix(c, end, t);
        if (contrast(m, back) >= want) return m;
    }
    return end;
}
fn faded(c: Rgb, back: Rgb, want: f32) Rgb {
    if (contrast(c, back) < want) return toward(c, back, want);
    var t: u32 = 8;
    while (t < 256 and contrast(mix(c, back, t), back) >= want) t += 8;
    return mix(c, back, t - 8);
}

fn hue(h: Hue) Rgb {
    return hues[@intFromEnum(h)];
}

fn tintRgb(t: Tint) Rgb {
    const b = bg.?;
    const d = dark();
    const pc = struct {
        fn f(x: u32) u32 {
            return x * 256 / 100;
        }
    }.f;
    return switch (t) {
        .none => b,
        .user => mix(b, hue(.blue), pc(if (d) 14 else 10)),
        .add => mix(b, hue(.green), pc(13)),
        .add_word => mix(b, hue(.green), pc(33)),
        .del => mix(b, hue(.red), pc(if (d) 13 else 10)),
        .del_word => mix(b, hue(.red), pc(if (d) 34 else 24)),
        .ask => mix(b, hue(.yellow), pc(if (d) 12 else 13)),
        .ask_head => mix(b, hue(.yellow), pc(if (d) 20 else 24)),
        .cap => mix(b, fg, pc(if (d) 18 else 14)),
    };
}

fn roleRgb(r: Role, back: Rgb) Rgb {
    return switch (r) {
        .text => toward(fg, back, 4.5),
        .strong => toward(fg, back, 12.5),
        .quiet, .comment => faded(fg, back, 4.6),
        .faint => faded(fg, back, 2.1),
        .live, .call => toward(hue(.blue), back, 4.5),
        .ok, .string => toward(hue(.green), back, 4.5),
        .bad => toward(hue(.red), back, 4.5),
        .you, .number => toward(hue(.yellow), back, 4.5),
        .keyword => toward(hue(.magenta), back, 4.5),
        .type, .code => toward(hue(.cyan), back, 4.5),
    };
}

pub const Style = struct { bold: bool = false, under: bool = false, italic: bool = false };

pub fn on(r: Role, t: Tint, st: Style) []const u8 {
    const S = struct {
        var b: [16][72]u8 = undefined;
        var i: usize = 0;
    };
    S.i = (S.i + 1) % S.b.len;
    var w = std.Io.Writer.fixed(&S.b[S.i]);
    write(&w, r, t, st) catch return "";
    return w.buffered();
}

fn write(w: *std.Io.Writer, r: Role, t: Tint, st: Style) !void {
    try w.writeAll("\x1b[0");
    const word = t == .add_word or t == .del_word;
    const d = depth();
    if (st.bold or (d != .full and word) or (d == .mono and (r == .bad or r == .you))) try w.writeAll(";1");
    if (st.italic or (r == .comment and d != .mono)) try w.writeAll(";3");
    if (st.under or (d != .full and word)) try w.writeAll(";4");
    switch (d) {
        .mono => switch (r) {
            .quiet, .faint, .comment => try w.writeAll(";2"),
            else => {},
        },
        .sixteen => try w.writeAll(switch (r) {
            .text, .strong, .type => "",
            .quiet, .comment, .faint => if (dark()) ";2" else "",
            .live, .call => ";34",
            .ok => ";32",
            .bad => ";31",
            .you => ";33",
            .keyword => ";35",
            .string, .number, .code => ";36",
        }),
        .full => {
            const back = tintRgb(t);
            if (r != .text or t != .none) {
                const c = roleRgb(r, back);
                try w.print(";38;2;{d};{d};{d}", .{ c[0], c[1], c[2] });
            }
            if (t != .none) try w.print(";48;2;{d};{d};{d}", .{ back[0], back[1], back[2] });
        },
    }
    if (t == .cap and d != .full) try w.writeAll(";7");
    try w.writeByte('m');
}

pub fn chip(r: Role) []const u8 {
    const S = struct {
        var b: [72]u8 = undefined;
    };
    if (depth() != .full) return std.fmt.bufPrint(&S.b, "{s}\x1b[1;7m", .{on(r, .none, .{})}) catch "";
    const back = roleRgb(r, bg.?);
    const c = toward(bg.?, back, 4.5);
    return std.fmt.bufPrint(&S.b, "\x1b[0;1;38;2;{d};{d};{d};48;2;{d};{d};{d}m", .{ c[0], c[1], c[2], back[0], back[1], back[2] }) catch "";
}

pub fn tinted(t: Tint) bool {
    return t != .none and depth() == .full;
}

const ask_colors = "\x1b]10;?\x1b\\\x1b]11;?\x1b\\\x1b]4;1;?\x1b\\\x1b]4;2;?\x1b\\\x1b]4;3;?\x1b\\\x1b]4;4;?\x1b\\\x1b]4;5;?\x1b\\\x1b]4;6;?\x1b\\";
const ask_end = "\x1b[c";
pub var waiting = false;
pub var cursor_row: ?usize = null;
pub var cursor_col: usize = 0;
pub var cursor_asks: usize = 0;
var asked = false;
pub const part_max = 256;
var part: [part_max]u8 = undefined;
pub var graphics = false;
pub var graphics_waits: usize = 0;
pub var graphics_said = false;
var part_n: usize = 0;

pub fn question() []const u8 {
    const ct = sys.getenv("COLORTERM") orelse "";
    const term = sys.getenv("TERM") orelse "";
    truecolor = std.mem.eql(u8, ct, "truecolor") or std.mem.eql(u8, ct, "24bit");
    for ([_][]const u8{ "ghostty", "kitty", "alacritty", "foot", "wezterm", "direct" }) |x| {
        if (std.mem.indexOf(u8, term, x) != null) truecolor = true;
    }
    if (mono or !truecolor or std.mem.eql(u8, term, "dumb")) return "";
    const first = !asked;
    waiting = true;
    asked = true;
    asked_at = sys.nowNs();
    if (first and vector.wanted()) {
        graphics_waits = 1;
        return ask_colors ++ vector.question ++ ask_end;
    }
    return ask_colors ++ ask_end;
}

pub fn cursorQuestion() []const u8 {
    cursor_row = null;
    cursor_asks += 1;
    asked_at = sys.nowNs();
    return "\x1b[6n";
}

pub const Climb = struct {
    before: usize = 0,
    unanswered: usize = 0,
    at_top: usize = 0,

    pub fn stuck(c: Climb) usize {
        return if (c.unanswered > 0) 0 else c.at_top -| 1;
    }
};
pub var climb = Climb{};

pub fn climbStart() void {
    climb = .{ .before = cursor_asks };
}

pub fn climbQuestion() []const u8 {
    climb.unanswered += 1;
    return cursorQuestion();
}

fn cursorAnswer(s: []const u8) ?usize {
    var n = [2]usize{ 0, 0 };
    var k: usize = 0;
    for (s[2..], 2..) |c, i| switch (c) {
        '0'...'9' => n[k] = @min(n[k] * 10 + (c - '0'), 9999),
        ';' => if (k == 0) {
            k = 1;
        } else return 0,
        'R' => {
            if (k == 0 or n[0] == 0) return 0;
            cursor_asks -= 1;
            if (climb.before > 0) {
                climb.before -= 1;
            } else if (climb.unanswered > 0) {
                climb.unanswered -= 1;
                climb.at_top += @intFromBool(n[0] == 1);
                return i + 1;
            }
            if (cursor_asks == 0) {
                cursor_row = n[0] - 1;
                cursor_col = n[1] -| 1;
            }
            return i + 1;
        },
        else => return 0,
    };
    return if (s.len > 2) null else 0;
}

pub var lone_esc = false;
var lone_at: u64 = 0;

var asked_at: u64 = 0;

pub fn awaited() bool {
    return (waiting or graphics_waits > 0 or cursor_asks > 0) and sys.nowNs() -| asked_at < std.time.ns_per_s;
}

pub fn pictureSent() void {
    graphics_waits += 1;
    asked_at = sys.nowNs();
}

pub fn escHeld() bool {
    return part_n == 1;
}

pub fn escFree(b: []u8) usize {
    if (!escHeld()) return 0;
    part_n = 0;
    lone_esc = true;
    lone_at = sys.nowNs();
    b[0] = 0x1b;
    return 1;
}

pub fn take(b: []u8, n0: usize) usize {
    if (!asked and cursor_asks == 0) return n0;
    const late = waiting and sys.nowNs() -| lone_at < std.time.ns_per_s;
    if (lone_esc and (awaited() or late)) for ([_][]const u8{ "_Gi=", "]10;", "]11;", "]4;" }) |start| if (std.mem.startsWith(u8, b[0..n0], start)) {
        part[0] = 0x1b;
        part_n = 1;
    };
    lone_esc = false;
    return strip(b, n0);
}

fn strip(b: []u8, n0: usize) usize {
    var n = n0;
    if (part_n > 0) {
        const k = @min(b.len - n, part_n);
        std.mem.copyBackwards(u8, b[k .. n + k], b[0..n]);
        @memcpy(b[0..k], part[0..k]);
        n += k;
        part_n = 0;
    }
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, b[0..n], i, 0x1b)) |a| {
        const s = b[a..n];
        const end = answer(s) orelse {
            if (s.len > part.len) return n;
            @memcpy(part[0..s.len], s);
            part_n = s.len;
            return a;
        };
        if (end == 0) {
            i = a + 1;
            continue;
        }
        std.mem.copyForwards(u8, b[a .. n - end], b[a + end .. n]);
        n -= end;
        i = a;
    }
    return n;
}

fn answer(s: []const u8) ?usize {
    if (s.len < 2) return if (waiting or awaited()) null else 0;
    if (s[1] == '[') {
        if (cursor_asks > 0 and s.len > 2 and s[2] != '?') return cursorAnswer(s);
        if (!waiting) return 0;
        if (s.len > 2 and s[2] != '?') return 0;
        if (s.len == 2) return 0;
        for (s[3..], 3..) |c, i| {
            if (c == 'c') {
                waiting = false;
                if (!graphics) graphics_waits = 0;
                return i + 1;
            }
            if (!std.ascii.isDigit(c) and c != ';') return 0;
        }
        return null;
    }
    if (s[1] == '_') return graphicsAnswer(s);
    if (s[1] != ']') return 0;
    if (s.len > 2 and s[2] != '1' and s[2] != '4') return 0;
    for (s[2..], 2..) |c, i| {
        if (c == 7 or c == 0x1b) {
            if (c == 0x1b and i + 1 == s.len) return null;
            learn(s[2..i]);
            return if (c == 7) i + 1 else i + 2;
        }
        if (c < 0x20 or i > part.len - 2) return 0;
    }
    return null;
}

fn graphicsAnswer(s: []const u8) ?usize {
    if (graphics_waits == 0) return 0;
    if (s.len == 2) return null;
    if (s[2] != 'G') return 0;
    const end = std.mem.indexOf(u8, s, "\x1b\\") orelse return if (s.len < part.len) null else 0;
    graphics_waits -= 1;
    graphics = std.mem.endsWith(u8, s[0..end], ";OK");
    graphics_said = true;
    return end + 2;
}

pub fn ground() struct { bg: Rgb, fg: Rgb } {
    return .{ .bg = bg orelse .{ 0x1a, 0x1b, 0x26 }, .fg = if (bg == null) .{ 0xc0, 0xca, 0xf5 } else fg };
}

fn learn(s: []const u8) void {
    const at = std.mem.indexOf(u8, s, "rgb:") orelse return;
    var c: Rgb = undefined;
    var it = std.mem.splitScalar(u8, s[at + 4 ..], '/');
    for (&c) |*x| {
        const h = it.next() orelse return;
        if (h.len == 0 or h.len > 4) return;
        const v = std.fmt.parseInt(u32, h, 16) catch return;
        const top = (@as(u32, 1) << @intCast(h.len * 4)) - 1;
        x.* = @intCast(v * 255 / top);
    }
    if (std.mem.startsWith(u8, s, "10;")) fg = c else if (std.mem.startsWith(u8, s, "11;")) bg = c else if (std.mem.startsWith(u8, s, "4;") and s.len > 3 and s[2] >= '1' and s[2] <= '6') {
        const i = s[2] - '1';
        if (!themed[i]) hues[i] = c;
    }
}

pub fn pretend(b: ?Rgb, f: Rgb) void {
    truecolor = b != null;
    bg = b;
    fg = f;
}

test "the cursor's row: only the answer to the last question counts, and none is left in the keys" {
    const t = std.testing;
    defer cursor_row = null;
    var b: [256]u8 = undefined;
    const S = struct {
        fn keys(o: []u8, s: []const u8) []const u8 {
            @memcpy(o[0..s.len], s);
            return o[0..take(o, s.len)];
        }
    };
    try t.expectEqualStrings("\x1b[3;1R", S.keys(&b, "\x1b[3;1R"));
    _ = cursorQuestion();
    _ = cursorQuestion();
    try t.expectEqualStrings("a\x1b[Ab", S.keys(&b, "a\x1b[A\x1b[3;1Rb"));
    try t.expectEqual(@as(?usize, null), cursor_row);
    try t.expectEqualStrings("", S.keys(&b, "\x1b[12"));
    try t.expectEqualStrings("y", S.keys(&b, ";40Ry"));
    try t.expectEqual(@as(?usize, 11), cursor_row);
}

test "a climb counts the steps that end in the window's first row, and leaves the other questions their answers" {
    const t = std.testing;
    defer {
        cursor_row = null;
        climb = .{};
    }
    const S = struct {
        fn answer(comptime s: []const u8) !void {
            var b = s[0..s.len].*;
            try t.expectEqual(@as(usize, 0), take(&b, b.len));
        }
    };
    _ = cursorQuestion();
    climbStart();
    for (0..4) |_| _ = climbQuestion();
    _ = cursorQuestion();
    try S.answer("\x1b[1;1R\x1b[2;1R\x1b[1;1R\x1b[1;1R");
    try t.expectEqual(@as(usize, 0), climb.stuck());
    try S.answer("\x1b[1;1R");
    try t.expectEqual(@as(usize, 2), climb.stuck());
    try t.expectEqual(@as(?usize, null), cursor_row);
    try S.answer("\x1b[9;1R");
    try t.expectEqual(@as(?usize, 8), cursor_row);
    try t.expectEqual(@as(usize, 2), climb.stuck());
}

test "a picture's answer is taken out of the keys wherever it is cut, and only while one is awaited" {
    const t = std.testing;
    defer {
        asked = false;
        graphics = false;
        graphics_said = false;
        graphics_waits = 0;
    }
    const reply = "\x1b_Gi=6387564,p=1;OK\x1b\\";
    var b: [256]u8 = undefined;
    asked = true;
    for (0..reply.len + 1) |cut| {
        graphics_waits = 0;
        pictureSent();
        graphics = false;
        var got: [16]u8 = undefined;
        var n: usize = 0;
        for ([_][]const u8{ "a", reply[0..cut], reply[cut..], "b" }) |s| {
            @memcpy(b[0..s.len], s);
            const k = take(&b, s.len);
            @memcpy(got[n .. n + k], b[0..k]);
            n += k;
        }
        try t.expectEqualStrings("ab", got[0..n]);
        try t.expect(graphics and graphics_waits == 0);
    }
    @memcpy(b[0..reply.len], reply);
    try t.expectEqual(reply.len, take(&b, reply.len));
    b[0] = 0x1b;
    try t.expectEqual(@as(usize, 1), take(&b, 1));
    graphics_waits = 1;
    try t.expectEqual(@as(usize, 0), take(&b, 1));
    try t.expect(escHeld() and escFree(&b) == 1 and b[0] == 0x1b and !escHeld());
    @memcpy(b[0 .. reply.len - 1], reply[1..]);
    try t.expectEqual(@as(usize, 0), take(&b, reply.len - 1));
    try t.expect(graphics_waits == 0 and !lone_esc);
    graphics_waits = 1;
    asked_at -|= 2 * std.time.ns_per_s;
    b[0] = 0x1b;
    try t.expectEqual(@as(usize, 1), take(&b, 1));
    pictureSent();
    graphics_waits = 1;
    const no = "x\x1b_Gi=6387564;ENOTSUPPORTED:no\x1b\\y";
    @memcpy(b[0..no.len], no);
    try t.expectEqualStrings("xy", b[0..take(&b, no.len)]);
    try t.expect(!graphics and graphics_said);
}

test "answers are taken out of the keys, also in pieces; the last one ends the wait" {
    const t = std.testing;
    defer pretend(null, .{ 200, 200, 200 });
    waiting = true;
    asked = true;
    defer asked = false;
    var b: [256]u8 = undefined;
    const s = "a\x1b]10;rgb:c0c0/caca/f5f5\x1b\\b\x1b]11;rgb:1a/1b/26\x07\x1b[A\x1b]11;rg";
    @memcpy(b[0..s.len], s);
    var n = take(&b, s.len);
    try t.expectEqualStrings("ab\x1b[A", b[0..n]);
    const r = "b:1f1f/ffff/0000\x1b\\c\x1b[?62;22cd\x1b[?1c";
    @memcpy(b[0..r.len], r);
    n = take(&b, r.len);
    try t.expectEqualStrings("cd\x1b[?1c", b[0..n]);
    try t.expect(!waiting);
    try t.expectEqual(Rgb{ 0x1f, 0xff, 0 }, bg.?);
    try t.expectEqual(Rgb{ 0xc0, 0xca, 0xf5 }, fg);
    const late = "e\x1b]4;1;rgb:ff/00/00\x07f\x1b]4;2;rgb:";
    @memcpy(b[0..late.len], late);
    n = take(&b, late.len);
    try t.expectEqualStrings("ef", b[0..n]);
    const end = "00/ff/00\x1b\\g\x1b[A";
    @memcpy(b[0..end.len], end);
    n = take(&b, end.len);
    try t.expectEqualStrings("g\x1b[A", b[0..n]);
    try t.expectEqual(Rgb{ 0, 0xff, 0 }, hues[1]);
}

test "a color answer cut after its Esc is no text, whole or cut again, and when it comes late" {
    const t = std.testing;
    defer pretend(null, .{ 200, 200, 200 });
    defer {
        waiting = false;
        asked = false;
        asked_at = 0;
    }
    asked = true;
    var b: [256]u8 = undefined;
    const reply = "]11;rgb:1f1f/ffff/0000\x07";
    for ([_]bool{ false, true }) |late| for (4..reply.len) |cut| {
        waiting = true;
        asked_at = if (late) 0 else sys.nowNs();
        bg = null;
        b[0] = 0x1b;
        try t.expectEqual(@as(usize, 0), take(&b, 1));
        try t.expect(escHeld() and escFree(&b) == 1);
        for ([_][]const u8{ reply[0..cut], reply[cut..] }) |s| {
            @memcpy(b[0..s.len], s);
            try t.expectEqual(@as(usize, 0), take(&b, s.len));
        }
        try t.expectEqual(Rgb{ 0x1f, 0xff, 0 }, bg.?);
    };
    for ([_]bool{ false, true }) |late| for ([_][]const u8{ "]", "]1", "]4", "]11", "_", "_G" }) |keys| {
        waiting = true;
        asked_at = if (late) 0 else sys.nowNs();
        graphics_waits = 1;
        defer graphics_waits = 0;
        b[0] = 0x1b;
        try t.expectEqual(@as(usize, 0), take(&b, 1));
        try t.expect(escFree(&b) == 1);
        @memcpy(b[0..keys.len], keys);
        try t.expectEqualStrings(keys, b[0..take(&b, keys.len)]);
    };
    waiting = false;
    b[0] = 0x1b;
    try t.expectEqual(@as(usize, 1), take(&b, 1));
    @memcpy(b[0..3], "]11");
    try t.expectEqual(@as(usize, 3), take(&b, 3));
}

test "text on every tint can be read, on dark and light" {
    const t = std.testing;
    defer pretend(null, .{ 200, 200, 200 });
    for ([_][2]Rgb{ .{ .{ 26, 27, 38 }, .{ 169, 177, 214 } }, .{ .{ 239, 241, 245 }, .{ 76, 79, 105 } }, .{ .{ 0, 0, 0 }, .{ 255, 255, 255 } }, .{ .{ 253, 246, 227 }, .{ 101, 123, 131 } } }) |p| {
        pretend(p[0], p[1]);
        for (std.enums.values(Tint)) |ti| for (std.enums.values(Role)) |r| {
            if (r == .faint) continue;
            try t.expect(contrast(roleRgb(r, tintRgb(ti)), tintRgb(ti)) >= 4.4);
        };
    }
}

test "16 colours without an answer, none under NO_COLOR" {
    const t = std.testing;
    pretend(null, .{ 200, 200, 200 });
    try t.expectEqualStrings("\x1b[0;31m", on(.bad, .del, .{}));
    try t.expectEqualStrings("\x1b[0;1;4;35m", on(.keyword, .add_word, .{}));
    mono = true;
    defer mono = false;
    for (std.enums.values(Tint)) |ti| for (std.enums.values(Role)) |r| {
        const s = on(r, ti, .{});
        try t.expect(std.mem.indexOf(u8, s, ";3") == null and std.mem.indexOf(u8, s, "48;") == null);
    };
}
