//! Reference side of the differential tests of the Blood port (see src/zigref_tests.blood).
//! Run by scripts/zigref.sh, which puts extract.zig (the functions of src/screen.zig and src/ui.zig
//! that awl.width ports, cut out of the sources) next to a copy of this file.
//!
//!   ref                 one line per family: its name and checksum (the constants of the tests)
//!   ref FAMILY          that family only
//!   ref FAMILY t        every value folded into that family's checksum, one per line (`u 12`,
//!                       `b 6162`): diff it with what `H.dump` writes on the Blood side
const std = @import("std");
const x = @import("extract.zig");
const mem = std.mem;
const P: u64 = 0x100000001b3;
var h: u64 = 0xcbf29ce484222325;
var trace = false;
var only: []const u8 = "";
fn want(name: []const u8) bool { return only.len == 0 or mem.eql(u8, only, name); }
fn hb(s: []const u8) void {
    if (trace) std.debug.print("b {x}\n", .{s});
    for (s) |c| { h ^= c; h *%= P; }
    h ^= '\n'; h *%= P;
}
fn hu(v: u64) void {
    if (trace) std.debug.print("u {d}\n", .{v});
    var i: u6 = 0;
    while (true) : (i += 8) { h ^= (v >> i) & 0xff; h *%= P; if (i == 56) break; }
}
fn ho(v: ?usize) void { hu(if (v) |n| n + 1 else 0); }
fn hbool(v: bool) void { hu(@intFromBool(v)); }
var seed: u64 = 0;
fn next() u64 {
    seed +%= 0x9e3779b97f4a7c15;
    var z = seed;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}
fn done(name: []const u8) void {
    if (!want(name)) { h = 0xcbf29ce484222325; return; }
    if (trace) return;
    std.debug.print("{s} 0x{x}\n", .{ name, h });
    h = 0xcbf29ce484222325;
}
/// `n` bytes drawn from `alpha`.
fn pick(b: []u8, n: usize, alpha: []const u8) []u8 {
    for (b[0..n]) |*c| c.* = alpha[next() % alpha.len];
    return b[0..n];
}
fn raw(b: []u8, n: *usize, cp: u32, len: usize) void {
    switch (len) {
        2 => { b[n.*] = @truncate(0xc0 | (cp >> 6)); b[n.* + 1] = @truncate(0x80 | (cp & 0x3f)); },
        3 => { b[n.*] = @truncate(0xe0 | (cp >> 12)); b[n.* + 1] = @truncate(0x80 | ((cp >> 6) & 0x3f)); b[n.* + 2] = @truncate(0x80 | (cp & 0x3f)); },
        else => { b[n.*] = @truncate(0xf0 | (cp >> 18)); b[n.* + 1] = @truncate(0x80 | ((cp >> 12) & 0x3f)); b[n.* + 2] = @truncate(0x80 | ((cp >> 6) & 0x3f)); b[n.* + 3] = @truncate(0x80 | (cp & 0x3f)); },
    }
    n.* += len;
}
/// A text of `toks` pieces: ASCII, escapes, UTF-8 of every length, bad bytes; sometimes cut short.
fn text(b: []u8, toks: usize) []u8 { return textOf(b, toks, false); }
fn textOf(b: []u8, toks: usize, safe: bool) []u8 {
    var n: usize = 0;
    for (0..toks) |_| {
        const k = next();
        const v: u32 = @truncate(k >> 8);
        switch (k % 16) {
            0...4 => { b[n] = @intCast(0x20 + v % 95); n += 1; },
            5 => { b[n] = ' '; n += 1; },
            6 => { b[n] = 0x1b; n += 1; },
            7 => { b[n] = '['; n += 1; },
            8 => { b[n] = "]P\\\x07\n\t;m0?("[v % 11]; n += 1; },
            9 => raw(b, &n, 0x80 + v % 0x780, 2),
            10 => raw(b, &n, 0x800 + v % 0xf800, 3),
            11 => raw(b, &n, 0x10000 + v % 0x110000, 4),
            12 => { b[n] = if (!safe) @as(u8, @truncate(v)) else if (v & 0x100 != 0) @as(u8, @intCast(0x80 + v % 0x40)) else @as(u8, @intCast(0xf8 + v % 8)); n += 1; },
            13 => { b[n] = @intCast(v % 0x20); n += 1; },
            14 => raw(b, &n, 0x4e00 + v % 0x100, 3),
            else => raw(b, &n, 0x300 + v % 0x70, 2),
        }
    }
    if (!safe and n > 0 and next() % 4 == 0) n -= 1;
    return b[0..n];
}
fn off(base: []const u8, part: []const u8) usize { return @intFromPtr(part.ptr) - @intFromPtr(base.ptr); }
fn hpart(base: []const u8, part: ?[]const u8) void {
    if (part) |p| { hu(off(base, p) + 1); hu(p.len); } else hu(0);
}
fn perr(e: anyerror) void { hu(if (e == error.InvalidCharacter) 0xE001 else if (e == error.Overflow) 0xE002 else 0xE0FF); }
fn pint(comptime T: type, s: []const u8, base: u8) void {
    if (std.fmt.parseInt(T, s, base)) |v| { hu(7); hu(@bitCast(@as(i64, v))); } else |e| perr(e);
}
fn puint(comptime T: type, s: []const u8, base: u8) void {
    if (std.fmt.parseInt(T, s, base)) |v| { hu(7); hu(v); } else |e| perr(e);
}
fn pf(s: []const u8) void {
    var t = s;
    if (t.len > 0 and (t[0] == '-' or t[0] == '+')) t = t[1..];
    if (t.len >= 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X')) return; // hex floats: not ported
    if (std.fmt.parseFloat(f64, s)) |v| {
        hu(if (std.math.isNan(v)) 0x7ff8000000000000 else @bitCast(v));
    } else |_| hu(0xE001);
}
fn uerr(e: anyerror) void {
    hu(switch (e) {
        error.Utf8InvalidStartByte => 0xE1, error.Utf8ExpectedContinuation => 0xE2, error.Utf8OverlongEncoding => 0xE3,
        error.Utf8EncodesSurrogateHalf => 0xE4, error.Utf8CodepointTooLarge => 0xE5, error.Utf8CannotEncodeSurrogateHalf => 0xE6,
        error.CodepointTooLarge => 0xE7, error.TruncatedInput => 0xE8, else => 0xEF,
    });
}
fn dec(s: []const u8) void {
    if (std.unicode.utf8Decode(s)) |v| hu(v) else |e| uerr(e);
}

pub fn main(init: std.process.Init.Minimal) void {
    const argv = init.args.vector;
    if (argv.len > 1) only = mem.span(argv[1]);
    if (argv.len > 2) trace = true;
    var b1: [4096]u8 = undefined;
    var b2: [4096]u8 = undefined;
    var b3: [4096]u8 = undefined;
    var b4: [8192]u8 = undefined;
    if (want("mem")) {
    // ---- std.mem -------------------------------------------------------------------------------
    seed = 11;
    for (0..40000) |_| {
        const r = next();
        const s = pick(&b1, if (r % 8 == 0) 50 + (r >> 8) % 30 else (r >> 8) % 14, "ab,; \tA\n");
        const n = pick(&b2, if ((r >> 16) % 16 == 0) 5 + (r >> 20) % 3 else (r >> 20) % 4, "ab,; \tA\n");
        const set = pick(&b3, (r >> 24) % 4, "ab,; \tA\n");
        const c = "ab,; \tA\n"[(r >> 28) % 8];
        const start = (r >> 32) % (s.len + 3);
        hbool(mem.eql(u8, s, n)); hbool(mem.startsWith(u8, s, n)); hbool(mem.endsWith(u8, s, n));
        ho(mem.indexOf(u8, s, n)); ho(mem.indexOfPos(u8, s, start, n)); ho(mem.lastIndexOf(u8, s, n));
        ho(mem.indexOfScalar(u8, s, c)); ho(mem.indexOfScalarPos(u8, s, start, c)); ho(mem.lastIndexOfScalar(u8, s, c));
        ho(mem.indexOfAny(u8, s, set)); ho(mem.indexOfAnyPos(u8, s, start, set)); ho(mem.indexOfNone(u8, s, set));
        ho(mem.indexOfNonePos(u8, s, start, set)); ho(mem.lastIndexOfAny(u8, s, set));
        if (n.len > 0) hu(mem.count(u8, s, n));
        hb(mem.trim(u8, s, set)); hb(mem.trimStart(u8, s, set)); hb(mem.trimEnd(u8, s, set));
        ho(mem.indexOfDiff(u8, s, n)); hbool(mem.allEqual(u8, s, c));
        hu(@intFromEnum(mem.order(u8, s, n))); hbool(mem.lessThan(u8, s, n));
        if (n.len > 0) {
            const size = mem.replacementSize(u8, s, n, set);
            hu(mem.replace(u8, s, n, set, &b4)); hb(b4[0..size]);
        }
        @memcpy(b4[0..s.len], s); mem.reverse(u8, b4[0..s.len]); hb(b4[0..s.len]);
        @memcpy(b4[0..s.len], s); mem.rotate(u8, b4[0..s.len], start % (s.len + 1)); hb(b4[0..s.len]);
    }
    }
    done("mem");
    if (want("split")) {
    seed = 12;
    for (0..40000) |_| {
        const r = next();
        const s = pick(&b1, (r >> 8) % 24, "ab,; \tA\n");
        const n = pick(&b2, 1 + (r >> 20) % 3, ",; a");
        const c = ",; a\n"[(r >> 28) % 5];
        {
            var it = mem.splitScalar(u8, s, c);
            hpart(s, it.peek()); hpart(s, it.first()); hpart(s, it.rest()); hpart(s, it.next()); hpart(s, it.rest());
            while (it.next()) |p| hpart(s, p);
            hpart(s, it.rest()); hpart(s, it.peek());
        }
        {
            var it = mem.splitSequence(u8, s, n);
            hpart(s, it.first()); hpart(s, it.rest());
            while (it.next()) |p| hpart(s, p);
            hpart(s, it.rest());
        }
        {
            var it = mem.splitAny(u8, s, n);
            hpart(s, it.first()); hpart(s, it.rest());
            while (it.next()) |p| hpart(s, p);
            hpart(s, it.rest());
        }
        {
            var it = mem.tokenizeScalar(u8, s, c);
            hpart(s, it.peek()); hpart(s, it.rest()); hpart(s, it.next()); hpart(s, it.rest());
            while (it.next()) |p| hpart(s, p);
            hpart(s, it.rest()); hpart(s, it.peek());
        }
        {
            var it = mem.tokenizeAny(u8, s, n);
            hpart(s, it.next()); hpart(s, it.rest());
            while (it.next()) |p| hpart(s, p);
            hpart(s, it.rest());
        }
        {
            var it = mem.tokenizeSequence(u8, s, n);
            hpart(s, it.next()); hpart(s, it.rest());
            while (it.next()) |p| hpart(s, p);
            hpart(s, it.rest());
        }
    }
    }
    done("split");
    if (want("ascii")) {
    seed = 13;
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        const a = std.ascii;
        hbool(a.isDigit(c)); hbool(a.isUpper(c)); hbool(a.isLower(c)); hbool(a.isAlphabetic(c)); hbool(a.isAlphanumeric(c));
        hbool(a.isHex(c)); hbool(a.isWhitespace(c)); hbool(a.isPrint(c)); hbool(a.isControl(c)); hbool(a.isAscii(c));
        hu(a.toLower(c)); hu(a.toUpper(c));
    }
    for (0..40000) |_| {
        const r = next();
        const s = pick(&b1, if (r % 8 == 0) 50 + (r >> 8) % 30 else (r >> 8) % 14, "aAbB,zZ ");
        const n = pick(&b2, if ((r >> 16) % 16 == 0) 5 + (r >> 20) % 3 else (r >> 20) % 4, "aAbB,zZ ");
        const start = (r >> 32) % (s.len + 3);
        const a = std.ascii;
        hbool(a.eqlIgnoreCase(s, n)); hbool(a.startsWithIgnoreCase(s, n)); hbool(a.endsWithIgnoreCase(s, n));
        ho(a.indexOfIgnoreCase(s, n)); ho(a.indexOfIgnoreCasePos(s, start, n));
        hb(a.lowerString(&b4, s)); hb(a.upperString(&b4, s));
    }
    }
    done("ascii");
    if (want("ints")) {
    seed = 14;
    for (0..20000) |_| {
        const v = next();
        mem.writeInt(u16, b1[0..2], @truncate(v), .big); mem.writeInt(u16, b1[2..4], @truncate(v), .little);
        mem.writeInt(u32, b1[4..8], @truncate(v), .big); mem.writeInt(u32, b1[8..12], @truncate(v), .little);
        mem.writeInt(u64, b1[12..20], v, .big); mem.writeInt(u64, b1[20..28], v, .little);
        hb(b1[0..28]);
        hu(mem.readInt(u16, b1[1..3], .big)); hu(mem.readInt(u16, b1[1..3], .little));
        hu(mem.readInt(u32, b1[13..17], .big)); hu(mem.readInt(u32, b1[13..17], .little));
        hu(mem.readInt(u64, b1[13..21], .big)); hu(mem.readInt(u64, b1[13..21], .little));
        hu(@bitCast(@as(i64, mem.readInt(i32, b1[13..17], .big)))); hu(@bitCast(mem.readInt(i64, b1[13..21], .big)));
        hu(std.math.divCeil(u64, v >> 20, 1 + (v & 0xfff)) catch unreachable);
        hu(std.math.lossyCast(u32, @as(i64, @bitCast(v)) >> @intCast(v % 40)));
        hu(std.math.clamp(v % 100, 20, 60));
    }
    }
    done("ints");
    if (want("parseint")) {
    seed = 15;
    for (0..200000) |_| {
        const r = next();
        const s = pick(&b1, (r >> 8) % 23, if (r % 3 == 0) "0123456789" else if (r % 3 == 1) "0123456789_+-abxXoOfFzZ " else "01_-+xb9f");
        const base: u8 = ([_]u8{ 10, 10, 10, 0, 16, 2, 8, 36 })[(r >> 16) % 8];
        puint(u8, s, base); puint(u16, s, base); puint(u32, s, base); puint(u64, s, base);
        pint(i8, s, base); pint(i16, s, base); pint(i32, s, base); pint(i64, s, base);
    }
    for ([_][]const u8{ "", "+", "-", "0", "-0", "+0", "00", "255", "256", "-1", "-128", "-129", "127", "128", "65535", "65536", "4294967295", "4294967296", "18446744073709551615", "18446744073709551616", "-9223372036854775808", "-9223372036854775809", "9223372036854775807", "9223372036854775808", "1_000", "_1", "1_", "1__0", "0x10", "0X10", "0b11", "0o17", "0x", "0x_1", "-0x10", "+0x10", " 1", "1 ", "0xff", "ff", "FF", "zz", "1e3", "١" }) |s| {
        for ([_]u8{ 0, 2, 8, 10, 16, 36 }) |base| {
            puint(u8, s, base); puint(u16, s, base); puint(u32, s, base); puint(u64, s, base);
            pint(i8, s, base); pint(i16, s, base); pint(i32, s, base); pint(i64, s, base);
        }
    }
    }
    done("parseint");
    if (want("utf8decode")) {
    // ---- std.unicode ---------------------------------------------------------------------------
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        if (std.unicode.utf8ByteSequenceLength(c)) |n| hu(n) else |e| uerr(e);
        dec(&[_]u8{c});
    }
    for (0xc0..0xe0) |a| for (0..256) |b| dec(&[_]u8{ @intCast(a), @intCast(b) });
    for (0xe0..0xf0) |a| for (0..256) |b| for (0..256) |c| dec(&[_]u8{ @intCast(a), @intCast(b), @intCast(c) });
    const samp = [_]u8{ 0x00, 0x7f, 0x80, 0x8f, 0x90, 0xa0, 0xbf, 0xc0, 0xff };
    for (0xf0..0xf8) |a| for (0..256) |b| for (samp) |c| for (samp) |d| dec(&[_]u8{ @intCast(a), @intCast(b), c, d });
    }
    done("utf8decode");
    if (want("utf8encode")) {
    {
        var cp: u32 = 0;
        while (cp < 0x200000) : (cp += 1) {
            const c: u21 = @intCast(cp);
            hbool(std.unicode.utf8ValidCodepoint(c));
            if (std.unicode.utf8CodepointSequenceLength(c)) |n| hu(n) else |e| uerr(e);
            var eb: [4]u8 = .{ 0, 0, 0, 0 };
            if (std.unicode.utf8Encode(c, &eb)) |n| { hu(n); hb(eb[0..n]); } else |e| uerr(e);
        }
    }
    }
    done("utf8encode");
    if (want("utf8text")) {
    seed = 21;
    for (0..100000) |_| {
        const s = text(&b1, next() % 12);
        hbool(std.unicode.utf8ValidateSlice(s));
        if (std.unicode.utf8CountCodepoints(s)) |n| hu(n) else |e| uerr(e);
    }
    }
    done("utf8text");
    if (want("cells")) {
    // ---- width ---------------------------------------------------------------------------------
    {
        var cp: u32 = 0;
        while (cp < 0x110000) : (cp += 1) {
            const c: u21 = @intCast(cp);
            hbool(x.invisible(c));
            var eb: [4]u8 = undefined;
            const n: usize = if (cp < 0x80) 1 else if (cp < 0x800) 2 else if (cp < 0x10000) 3 else 4;
            if (n == 1) eb[0] = @intCast(cp) else { var k: usize = 0; raw(&eb, &k, cp, n); }
            hu(x.screen.cells(eb[0..n]));
        }
        while (cp < 0x200000) : (cp += 0x101) hbool(x.invisible(@intCast(cp)));
    }
    }
    done("cells");
    if (want("width")) {
    seed = 22;
    for (0..100000) |_| {
        const r = next();
        const s = text(&b1, r % 14);
        const w = (r >> 8) % 16;
        hu(x.cellsOf(s)); hu(x.clipCells(s, w)); hu(x.rowEnd(s, w)); hbool(x.plainAscii(s));
        const room = if ((r >> 16) % 4 == 0) (r >> 20) % (s.len + 1) else s.len + 8 * 14;
        hb(b4[0..x.plainText(b4[0..room], s)]);
        for (s, 0..) |c, i| if (c == 0x1b) {
            hu(x.escapeEnd(s, i));
            hu(x.escEnd(s, i));
        };
        var i: usize = 0;
        var cols: usize = 0;
        while (i < s.len) { i += x.step(s, i, &cols); hu(i); hu(cols); }
    }
    }
    done("width");
    if (want("widthsafe")) {
    seed = 23;
    for (0..100000) |_| {
        const r = next();
        const s = textOf(&b1, r % 14, true);
        const w = (r >> 8) % 16;
        hu(x.cellsOf(s)); hu(x.clipCells(s, w)); hu(x.rowEnd(s, w)); hbool(x.plainAscii(s));
        const room = if ((r >> 16) % 4 == 0) (r >> 20) % (s.len + 1) else s.len + 8 * 14;
        hb(b4[0..x.plainText(b4[0..room], s)]);
        for (s, 0..) |c, i| if (c == 0x1b) {
            hu(x.escapeEnd(s, i));
            hu(x.escEnd(s, i));
        };
        var i: usize = 0;
        var cols: usize = 0;
        while (i < s.len) { i += x.step(s, i, &cols); hu(i); hu(cols); }
    }
    }
    done("widthsafe");
    if (want("parsefloat")) {
    seed = 41;
    for (0..300000) |_| {
        const r = next();
        const n = if (r % 64 == 0) 300 + (r >> 8) % 150 else if (r % 4 == 0) 15 + (r >> 8) % 12 else (r >> 8) % 9;
        const s = pick(&b1, n, if ((r >> 20) % 4 != 0) "0123456789." else if ((r >> 20) % 8 == 1) "0123456789.eE+-_" else "0123456789");
        pf(s);
    }
    for (0..100000) |_| {
        // digits, a point, an exponent: the shapes where rounding is hard
        const r = next();
        var n: usize = 0;
        if (r % 5 == 0) { b1[n] = if (r % 2 == 0) '-' else '+'; n += 1; }
        const di = (r >> 8) % 20;
        for (0..di) |_| { b1[n] = '0' + @as(u8, @intCast(next() % 10)); n += 1; }
        if ((r >> 16) % 2 == 0) {
            b1[n] = '.'; n += 1;
            const df = (r >> 20) % 22;
            for (0..df) |_| { b1[n] = '0' + @as(u8, @intCast(next() % 10)); n += 1; }
        }
        if ((r >> 28) % 2 == 0) {
            b1[n] = if ((r >> 29) % 2 == 0) 'e' else 'E'; n += 1;
            const es = (r >> 32) % 3;
            if (es == 1) { b1[n] = '-'; n += 1; } else if (es == 2) { b1[n] = '+'; n += 1; }
            const ev = (r >> 36) % 400;
            n += (std.fmt.bufPrint(b1[n..], "{d}", .{ev}) catch unreachable).len;
        }
        pf(b1[0..n]);
    }
    for ([_][]const u8{ "", ".", "0", "0.", ".0", "1.", ".5", "1..2", "1.2.3", "+", "-", "+1", "-1", "--1", "+-1", "1e5", "1E5", "1e", "1e+", "1e-", "e5", ".e5", "1.e5", "1_000", "_1", "1_", "1__0", "1_.5", "1._5", "1e1_0", "1_e5", "inf", "INF", "Inf", "+inf", "-inf", "infinity", "INFINITY", "-Infinity", "infinit", "infinityx", "nan", "NaN", "-nan", "nanx", " 1", "1 ", "1f", "1.5f", "0.1", "0.2", "0.3", "1.7976931348623157e308", "1.7976931348623159e308", "1e309", "4.9e-324", "2.4703282292062327e-324", "2.4703282292062328e-324", "1e-400", "9007199254740993", "9007199254740992.5", "0.000000000000000000000000000001", "123456789012345678901234567890", "5e-324", "2.2250738585072011e-308", "2.2250738585072014e-308", "00000.5", "0e999999999999", "1e99999999999999999999", "1e-99999999999999999999" }) |s| pf(s);
    }
    done("parsefloat");
    if (want("fmt")) {
    // ---- std.fmt -------------------------------------------------------------------------------
    seed = 31;
    for (0..30000) |_| {
        const r = next();
        const u: u64 = next() >> @intCast(r % 64);
        const i: i64 = @as(i64, @bitCast(next())) >> @intCast((r >> 8) % 64);
        inline for (.{ "{d}", "{x}", "{X}", "{o}", "{b}", "{d:0>2}", "{d:0>3}", "{d:0>4}", "{d:0>6}", "{d:>6}", "{d: >4}", "{d: >3}", "{d: >10}", "{d:>4}", "{d:>2}", "{d: >6}", "{d: >5}", "{x:0>4}", "{x:0>16}", "{X:0>2}", "{o:0>4}", "{d:<5}", "{d:^7}", "{d:*^8}", "{}", "{any}", "a{d}b{{}}" }) |f|
            hb(std.fmt.bufPrint(&b4, f, .{u}) catch "ERR");
        inline for (.{ "{d}", "{d:0>4}", "{d: >6}", "{d:<6}", "{x}", "{X:0>4}", "{o}", "{b}", "{}", "{any}" }) |f|
            hb(std.fmt.bufPrint(&b4, f, .{i}) catch "ERR");
        const c: u8 = @truncate(r >> 16);
        hb(std.fmt.bufPrint(&b4, "{c}|{d}|{x}|{c:>3}|{X:0>2}", .{ c, c, c, c, c }) catch "ERR");
        const cp: u21 = @truncate(r >> 24);
        hb(std.fmt.bufPrint(&b4, "{u}|{u:>3}", .{ cp, cp % 0x3000 }) catch "ERR");
        const s = text(&b1, (r >> 48) % 9);
        inline for (.{ "{s}", "{s:<12}", "{s:<11}", "{s:<10}", "{s:>8}", "{s:^9}", "{s:-<6}", "{s:3}" }) |f|
            hb(std.fmt.bufPrint(&b4, f, .{s}) catch "ERR");
        hb(std.fmt.bufPrint(&b4, "{{{s}}} {d}% {d:0>2}:{d:0>2} {x}", .{ s, u % 101, u % 24, i & 63, c }) catch "ERR");
        hb(std.fmt.bufPrint(b4[0 .. (r >> 40) % 40], "{s}-{d}", .{ s, u }) catch "NoSpaceLeft");
    }
    }
    done("fmt");
    if (want("more")) {
    // ---- std.hash.Wyhash, std.fs.path, std.time.epoch, std.base64 (awl.zig, src/zig_more.blood) ---
    seed = 41;
    for (0..40000) |_| {
        const r = next();
        const n = if (r % 4 == 0) (r >> 8) % 200 else (r >> 8) % 40;
        const s = pick(&b1, n, "ab/.c \xff\x00");
        const sd = next() >> @intCast((r >> 16) % 64);
        hu(std.hash.Wyhash.hash(sd, s));
        var w = std.hash.Wyhash.init(sd);
        const c1 = (r >> 24) % (n + 1);
        const c2 = c1 + (r >> 32) % (n - c1 + 1);
        w.update(s[0..c1]); w.update(s[c1..c2]); hu(w.final()); w.update(s[c2..]); hu(w.final());
        const p = pick(&b2, (r >> 40) % 12, "ab/.");
        hpart(p, std.fs.path.dirname(p)); hb(std.fs.path.basename(p)); hb(std.fs.path.extension(p)); hb(std.fs.path.stem(p));
        const secs = next() % 253402300800; // before the year 10000
        const es = std.time.epoch.EpochSeconds{ .secs = secs };
        const yd = es.getEpochDay().calculateYearDay(); const md = yd.calculateMonthDay(); const ds = es.getDaySeconds();
        hu(yd.year); hu(md.month.numeric()); hu(md.day_index + 1); hu(ds.getHoursIntoDay()); hu(ds.getMinutesIntoHour()); hu(ds.getSecondsIntoMinute());
        hb(std.base64.standard.Encoder.encode(&b4, s));
    }
    }
    done("more");
}
