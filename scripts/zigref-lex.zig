// Reference output for a one-off check of awl.lex (540 KB of token kinds agreed; no test pins it), from the Zig code itself.
// Not part of any build. To run it, put it beside the Zig sources:
//     mkdir /tmp/ref && cp src/*.zig scripts/zigref-lex*.zig /tmp/ref && cd /tmp/ref && zig run zigref-lex.zig > out
// The Blood test redoes the same steps with the same generator and pins the length of `out` and
// its FNV-1a (64 bit): python3 -c "import sys;d=open('out','rb').read();h=0xcbf29ce484222325
// for c in d: h=((h^c)*0x100000001b3)&(2**64-1)
// print(len(d),h)"
// Change both sides together.
const std = @import("std");
const lex = @import("lex.zig");
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var obuf: [1 << 16]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &obuf);
    const w = &fw.interface;
    const src = @embedFile("tools.zig");
    for ([_][]const u8{ "a.zig", "x/y.PY", "q.sql", "t.php", "Makefile", "a.b/", "none.txt", "a.lua", "dir.rs/" }) |name| {
        var st = lex.State{};
        const lang = lex.langOf(name);
        try w.print("{d}{d}{d}{d}\n", .{ @intFromBool(lang.hash), @intFromBool(lang.slash), @intFromBool(lang.dash), @intFromBool(lang.known) });
        var it = std.mem.splitScalar(u8, src[0..60000], '\n');
        while (it.next()) |line| {
            var i: usize = 0;
            var k: lex.Kind = undefined;
            while (i < line.len) {
                const m = lex.next(line[i..], lang, &st, &k);
                for (0..m) |_| try w.writeByte(" cs0kfT"[@intFromEnum(k)]);
                i += m;
            }
            try w.writeByte('\n');
        }
    }
    try w.flush();
}
