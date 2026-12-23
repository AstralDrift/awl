// Reference output for src/summary_tests.blood ("differential: ..."), from the Zig code itself.
// Not part of any build. To run it, put it beside the Zig sources:
//     mkdir /tmp/ref && cp src/*.zig scripts/zigref-summary*.zig /tmp/ref && cd /tmp/ref && zig run zigref-summary.zig > out
// The Blood test redoes the same steps with the same generator and pins the length of `out` and
// its FNV-1a (64 bit): python3 -c "import sys;d=open('out','rb').read();h=0xcbf29ce484222325
// for c in d: h=((h^c)*0x100000001b3)&(2**64-1)
// print(len(d),h)"
// Change both sides together.
const std = @import("std");
const cases = @import("zigref-summary-cases.zig");
var x: u64 = 7;
fn rnd() u64 {
    x = x *% 6364136223846793005 +% 1442695040888963407;
    return x >> 33;
}
fn one(w: *std.Io.Writer, args: []const u8) !void {
    const parsed = std.json.parseFromSlice(struct { command: ?[]const u8 = null, cmd: ?[]const u8 = null, script: ?[]const u8 = null }, std.heap.page_allocator, args, .{ .ignore_unknown_fields = true }) catch null;
    defer if (parsed) |p| p.deinit();
    const cmd_v: ?[]const u8 = if (parsed) |p| p.value.command orelse p.value.cmd orelse p.value.script else null;
    if (cmd_v) |v| try w.print("{x}\n", .{v}) else try w.writeAll("null\n");
}
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var obuf: [1 << 16]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &obuf);
    const w = &fw.interface;
    for (cases.hand) |h| try one(w, h);
    var s: [1024]u8 = undefined;
    for (0..20000) |_| {
        const b = cases.base[rnd() % cases.base.len];
        var n = b.len;
        @memcpy(s[0..n], b);
        for (0..1 + rnd() % 3) |_| {
            const op = rnd() % 3;
            const pos = rnd() % (n + 1);
            const a = cases.alpha[rnd() % cases.alpha.len];
            if (op == 0) { // drop one or two bytes
                const k = @min(1 + rnd() % 2, n - pos);
                std.mem.copyForwards(u8, s[pos .. n - k], s[pos + k .. n]);
                n -= k;
            } else if (op == 1 or pos == n) { // put `a` in
                std.mem.copyBackwards(u8, s[pos + a.len .. n + a.len], s[pos..n]);
                @memcpy(s[pos..][0..a.len], a);
                n += a.len;
            } else { // `a` in place of one byte
                std.mem.copyBackwards(u8, s[pos + a.len .. n + a.len - 1], s[pos + 1 .. n]);
                @memcpy(s[pos..][0..a.len], a);
                n = n + a.len - 1;
            }
        }
        try one(w, s[0..n]);
    }
    try w.flush();
}
