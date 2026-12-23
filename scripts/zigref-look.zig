// Reference output for src/look_tests.blood ("differential: ..."), from the Zig code itself.
// Not part of any build. To run it, put it beside the Zig sources:
//     mkdir /tmp/ref && cp src/*.zig scripts/zigref-look*.zig /tmp/ref && cd /tmp/ref && zig run zigref-look.zig > out
// The Blood test redoes the same steps with the same generator and pins the length of `out` and
// its FNV-1a (64 bit): python3 -c "import sys;d=open('out','rb').read();h=0xcbf29ce484222325
// for c in d: h=((h^c)*0x100000001b3)&(2**64-1)
// print(len(d),h)"
// Change both sides together.
const std = @import("std");
const look = @import("look.zig");
const sys = @import("sys.zig");

var x: u64 = 43;
fn rnd() u64 {
    x = x *% 6364136223846793005 +% 1442695040888963407;
    return x >> 33;
}
fn rb() u8 {
    return @intCast(rnd() & 0xff);
}
fn all(w: *std.Io.Writer) !void {
    for (std.enums.values(look.Tint)) |ti| for (std.enums.values(look.Role)) |r| {
        try w.writeAll(look.on(r, ti, .{}));
        try w.writeAll(look.on(r, ti, .{ .bold = true, .italic = true }));
        try w.writeAll(look.on(r, ti, .{ .under = true }));
        try w.writeByte('\n');
    };
    for (std.enums.values(look.Role)) |r| try w.writeAll(look.chip(r));
    try w.print("\n{d}{d}\n", .{ @intFromBool(look.dark()), @intFromEnum(look.depth()) });
}
const frags = [_][]const u8{
    "\x1b]10;rgb:", "\x1b]11;rgb:", "\x1b]4;1;rgb:", "\x1b]4;2;rgb:", "\x1b]4;6;rgb:", "\x1b]4;7;rgb:", "c0c0/", "ff/", "0/", "12345/", "+f/", "f_f/", "zz/", "1a", "\x07", "\x1b\\", "\x1b", "\x1b[", "?", "62;22", "c", "3;1R", "12", ";40R", "x", "\x1b[A", "\x1b]", "rgb:", "/", "\x1b[?", "R", ";", "\x01",
    "long-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", "\x1b]4;2;?", "8/", "a0/", "fff/", "\x07", "\x1b\\",
};
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var obuf: [1 << 16]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &obuf);
    const w = &fw.interface;
    const fixed = [_][2]look.Rgb{ .{ .{ 26, 27, 38 }, .{ 169, 177, 214 } }, .{ .{ 239, 241, 245 }, .{ 76, 79, 105 } }, .{ .{ 0, 0, 0 }, .{ 255, 255, 255 } }, .{ .{ 253, 246, 227 }, .{ 101, 123, 131 } } };
    for (fixed) |p| {
        look.pretend(p[0], p[1]);
        try all(w);
    }
    for (0..36) |k| {
        look.pretend(.{ rb(), rb(), rb() }, .{ rb(), rb(), rb() });
        if (k % 3 == 1) look.theme(([_][]const u8{ "red", "green", "yellow", "blue", "magenta", "cyan", "accent", "pink" })[rnd() % 8], .{ rb(), rb(), rb() });
        try all(w);
    }
    look.pretend(null, .{ 200, 200, 200 });
    try all(w);
    look.mono = true;
    try all(w);
    look.mono = false;
    // the answers
    sys.envp = &.{ "COLORTERM=truecolor", "TERM=xterm" };
    try w.writeAll(look.question());
    var b: [256]u8 = undefined;
    for (0..3000) |_| {
        const what = rnd() % 16;
        if (what < 4) try w.writeAll(look.cursorQuestion());
        if (what == 5) try w.writeAll(look.question());
        var n: usize = 0;
        for (0..1 + rnd() % 6) |_| {
            const f = frags[rnd() % frags.len];
            if (n + f.len > 150) break;
            @memcpy(b[n..][0..f.len], f);
            n += f.len;
        }
        n = look.take(&b, n);
        try w.writeAll(b[0..n]);
        try w.print("|{d}|{d}|", .{ @intFromBool(look.waiting), if (look.cursor_row) |r| @as(i64, @intCast(r)) else -1 });
        try w.writeAll(look.on(.bad, .del, .{}));
        try w.writeAll(look.on(.ok, .add, .{}));
        try w.writeAll(look.on(.you, .ask, .{}));
        try w.writeAll(look.on(.keyword, .user, .{}));
        try w.writeAll(look.on(.code, .cap, .{}));
        try w.writeAll(look.on(.live, .none, .{}));
        try w.writeByte('\n');
    }
    try w.flush();
}
