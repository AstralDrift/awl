//! Reference side of the float formatting tests (src/fmt_tests.blood). Run by scripts/zigref.sh.
//!   ffmt                one line per family: name and checksum
//!   ffmt FAMILY         that family's lines themselves ({d} {d:.0} {d:.1} {d:.2} {d:.4} of each value)
const std = @import("std");
var h: u64 = 0xcbf29ce484222325;
var dump = false;
fn feed(s: []const u8) void {
    for (s) |c| { h ^= c; h *%= 0x100000001b3; }
    h ^= '\n'; h *%= 0x100000001b3;
    if (dump) std.debug.print("{s}\n", .{s});
}
var seed: u64 = 0;
fn next() u64 {
    seed +%= 0x9e3779b97f4a7c15;
    var z = seed;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}
fn all(f: f64) void {
    var b: [2048]u8 = undefined;
    feed(std.fmt.bufPrint(&b, "{d}", .{f}) catch "ERR");
    feed(std.fmt.bufPrint(&b, "{d:.0}", .{f}) catch "ERR");
    feed(std.fmt.bufPrint(&b, "{d:.1}", .{f}) catch "ERR");
    feed(std.fmt.bufPrint(&b, "{d:.2}", .{f}) catch "ERR");
    feed(std.fmt.bufPrint(&b, "{d:.4}", .{f}) catch "ERR");
}
fn done(name: []const u8) void {
    std.debug.print("{s} {x}\n", .{ name, h });
    h = 0xcbf29ce484222325;
}
pub fn main(init: std.process.Init.Minimal) void {
    const argv = init.args.vector;
    const which = if (argv.len > 1) std.mem.span(argv[1]) else "";
    dump = which.len > 0;
    const eq = std.mem.eql;
    if (!dump or eq(u8, which, "k1000")) { var n: u64 = 0; while (n < 200000) : (n += 1) all(@as(f64, @floatFromInt(n)) / 1000); if (!dump) done("k1000"); }
    if (!dump or eq(u8, which, "k1024")) { var n: u64 = 0; while (n < 100000) : (n += 7) all(@as(f64, @floatFromInt(n)) / 1024); if (!dump) done("k1024"); }
    if (!dump or eq(u8, which, "bits")) { seed = 1; var n: u64 = 0; while (n < 3000) : (n += 1) all(@bitCast(next())); if (!dump) done("bits"); }
    if (!dump or eq(u8, which, "dec")) { seed = 2; var n: u64 = 0; while (n < 20000) : (n += 1) {
        const a = next(); const m = a % 1000000; const d: f64 = switch ((a >> 32) % 6) { 0 => 1, 1 => 10, 2 => 100, 3 => 1000, 4 => 10000, else => 100000 };
        const f = @as(f64, @floatFromInt(m)) / d; all(if ((a >> 40) & 1 == 1) -f else f);
    } if (!dump) done("dec"); }
    if (!dump or eq(u8, which, "small")) { seed = 3; var n: u64 = 0; while (n < 20000) : (n += 1) {
        const a = next(); const f = @as(f64, @floatFromInt(a % 100000)) * 1e-7 * @as(f64, @floatFromInt((a >> 20) % 1000)); all(f);
    } if (!dump) done("small"); }
    if (!dump or eq(u8, which, "edge")) {
        for ([_]f64{ 0, -0.0, 0.5, 0.05, 0.005, 0.049, 0.95, 0.995, 9.5, 9.95, 99.5, 0.45, 1.5, 2.5, 0.25, 0.35, 1e21, 1e22, 1e23, 1e-7, 1e-5, 123456789012345680.0, 4.9e-324, 1.7976931348623157e308, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64), 1.005, 0.15, 0.1, 0.2, 0.3, 5, 15, 0.999, 0.9999, 0.99995, 0.00005, 0.00004, 0.5e-4 }) |f| all(f);
        if (!dump) done("edge");
    }
}
