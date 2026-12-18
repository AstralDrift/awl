//! A growable byte buffer backed by one reserved virtual region.
//! It never reallocates or copies: pages become resident only when touched,
//! so RSS tracks what is actually used. `reset` hands the pages back.
const std = @import("std");
const linux = std.os.linux;

pub const Buf = struct {
    base: ?[*]u8 = null,
    len: usize = 0,
    cap: usize,

    /// Comptime-callable (buffers are container-level vars), so the cap is rounded to the
    /// largest page size the target can have: 4 KB on x86_64, 64 KB on aarch64. Only
    /// virtual space; pages still become resident one real page at a time.
    pub fn init(cap: usize) Buf {
        // At least one page: a cap of 0 would ask mmap for 0 bytes, which Linux refuses (EINVAL),
        // and reserve panics. llm.setDetail sizes its buffer from the text, which can be empty.
        return .{ .cap = std.mem.alignForward(usize, @max(cap, 1), std.heap.page_size_max) };
    }

    fn reserve(self: *Buf) void {
        const rc = linux.mmap(null, self.cap, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
        if (linux.errno(rc) != .SUCCESS) @panic("mmap");
        self.base = @ptrFromInt(rc);
        // With THP "always" the first touch of a large region would fault in a whole 2 MB page.
        _ = linux.madvise(self.base.?, self.cap, linux.MADV.NOHUGEPAGE);
    }

    pub fn items(self: *const Buf) []u8 {
        const b = self.base orelse return &.{};
        return b[0..self.len];
    }

    /// Grow by n bytes and return the new tail. Truncates silently at capacity.
    pub fn extend(self: *Buf, n: usize) []u8 {
        if (self.base == null) self.reserve();
        const k = @min(n, self.cap - self.len);
        const out = self.base.?[self.len .. self.len + k];
        self.len += k;
        return out;
    }

    pub fn add(self: *Buf, s: []const u8) void {
        const dst = self.extend(s.len);
        @memcpy(dst, s[0..dst.len]);
    }

    pub fn byte(self: *Buf, c: u8) void {
        self.add(&[_]u8{c});
    }

    /// Formatted append of any length (truncated only at capacity). Formats straight
    /// into the reserved region; pages are touched only as text is written.
    pub fn print(self: *Buf, comptime fmt: []const u8, args: anytype) void {
        if (comptime simple(fmt, @TypeOf(args))) {
            var list: [args.len]Arg = undefined;
            inline for (args, 0..) |x, i| list[i] = switch (@typeInfo(@TypeOf(x))) {
                .int => |n| if (n.signedness == .signed) .{ .i = x } else .{ .u = x },
                .comptime_int => .{ .i = x },
                else => .{ .s = x },
            };
            return self.fill(fmt, &list);
        }
        self.format(fmt, args);
    }

    fn format(self: *Buf, comptime fmt: []const u8, args: anytype) void {
        if (self.base == null) self.reserve();
        var w = std.Io.Writer.fixed(self.base.?[self.len..self.cap]);
        w.print(fmt, args) catch {};
        self.len += w.end;
    }

    /// `print` for a format of plain {s} and {d} (nearly all of them): one function, where std.fmt
    /// compiles a new one for every format string (about 130 bytes a call).
    fn fill(self: *Buf, fmt: []const u8, args: []const Arg) void {
        var k: usize = 0;
        var i: usize = 0;
        while (std.mem.indexOfAnyPos(u8, fmt, i, "{}")) |at| {
            self.add(fmt[i..at]);
            if (fmt[at + 1] == fmt[at]) { // {{ or }}
                self.byte(fmt[at]);
                i = at + 2;
                continue;
            }
            switch (args[k]) {
                .s => |s| self.add(s),
                .u => |n| self.format("{d}", .{n}),
                .i => |n| self.format("{d}", .{n}),
            }
            k += 1;
            i = at + 3;
        }
        self.add(fmt[i..]);
    }

    pub fn free(self: *Buf) void {
        if (self.base) |b| _ = linux.munmap(b, self.cap);
        self.base = null;
        self.len = 0;
    }

    pub fn full(self: *const Buf) bool {
        return self.len == self.cap;
    }

    /// Drop contents. Pages past `keep` bytes are returned to the kernel.
    pub fn reset(self: *Buf) void {
        self.truncate(0);
    }

    pub fn truncate(self: *Buf, n: usize) void {
        if (n >= self.len) return;
        const keep: usize = 64 * 1024;
        if (self.base) |b| {
            const from = std.mem.alignForward(usize, @max(n, keep), std.heap.pageSize());
            const to = std.mem.alignForward(usize, self.len, std.heap.pageSize());
            if (to > from) _ = linux.madvise(b + from, to - from, linux.MADV.DONTNEED);
        }
        self.len = n;
    }
};

const Arg = union(enum) { s: []const u8, u: u64, i: i64 };

/// Is every placeholder in `fmt` a {s} of text or a {d} of an integer? std.fmt checks the rest.
fn simple(comptime fmt: []const u8, comptime Args: type) bool {
    @setEvalBranchQuota(20_000);
    const fields = @typeInfo(Args).@"struct".fields;
    var k: usize = 0;
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '{' and fmt[i] != '}') continue;
        if (i + 1 < fmt.len and fmt[i + 1] == fmt[i]) {
            i += 1;
            continue;
        }
        if (k == fields.len or i + 2 >= fmt.len or fmt[i + 2] != '}') return false;
        const T = fields[k].type;
        const fits = switch (fmt[i + 1]) {
            's' => switch (@typeInfo(T)) {
                .pointer => |p| (p.size == .slice and p.child == u8) or (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8),
                else => false,
            },
            'd' => switch (@typeInfo(T)) {
                .int => |n| n.bits <= 64,
                .comptime_int => true,
                else => false,
            },
            else => false,
        };
        if (!fits) return false;
        k += 1;
        i += 2;
    }
    return k == fields.len;
}

/// JSON string escaping with UTF-8 repair (invalid bytes become U+FFFD).
pub fn escape(out: *Buf, s: []const u8) void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            switch (c) {
                '"' => out.add("\\\""),
                '\\' => out.add("\\\\"),
                '\n' => out.add("\\n"),
                '\r' => out.add("\\r"),
                '\t' => out.add("\\t"),
                0...8, 11, 12, 14...0x1f, 0x7f => out.print("\\u{x:0>4}", .{c}),
                else => out.byte(c),
            }
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
        if (n != 0 and i + n <= s.len) {
            if (std.unicode.utf8Decode(s[i .. i + n])) |_| {
                out.add(s[i .. i + n]);
                i += n;
                continue;
            } else |_| {}
        }
        out.add("\u{FFFD}");
        i += 1;
    }
}

/// Write `"s"` as a JSON string literal.
pub fn str(out: *Buf, s: []const u8) void {
    out.byte('"');
    escape(out, s);
    out.byte('"');
}

test "escape" {
    var b = Buf.init(4096);
    str(&b, "a\"b\\\n\x01\xff\xe2\x82\xac");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\\\n\\u0001\u{FFFD}\u{20AC}\"", b.items());
}

test "a buffer made for no bytes still takes text (no mmap of 0 bytes)" {
    var b = Buf.init(0);
    defer b.free();
    b.add("");
    b.add("x");
    try std.testing.expectEqualStrings("x", b.items());
}

test "truncate keeps content below n" {
    var b = Buf.init(1 << 20);
    var big: [200 * 1024]u8 = undefined;
    @memset(&big, 'x');
    b.add(&big);
    b.truncate(10);
    try std.testing.expectEqual(@as(usize, 10), b.len);
    b.add("yz");
    try std.testing.expectEqualStrings("xxxxxxxxxxyz", b.items());
}

test "print: long output is kept whole" {
    var b = Buf.init(1 << 16);
    defer b.free();
    b.print("<{s}>", .{"y" ** 5000});
    try std.testing.expectEqual(@as(usize, 5002), b.len);
    try std.testing.expectEqualStrings(">", b.items()[5001..]);
}

test "print: {s} and {d} write what std.fmt writes" {
    var b = Buf.init(4096);
    defer b.free();
    const lit = "lit";
    const part: []const u8 = "{d} {{x}}"; // text is never read as a format
    const neg: i32 = -7;
    const big: u64 = std.math.maxInt(u64);
    b.print("{{\"a\":\"{s}\",\"b\":{d}}} {s}|{d}|{d}|{s}", .{ lit, neg, part, big, 0, "" });
    try std.testing.expectEqualStrings("{\"a\":\"lit\",\"b\":-7} {d} {{x}}|18446744073709551615|0|", b.items());
    b.reset();
    b.print("no placeholder", .{});
    b.print(" {d: >4} {x} {s}", .{ 5, 255, lit }); // other placeholders go to std.fmt
    try std.testing.expectEqualStrings("no placeholder    5 ff lit", b.items());
    var small = Buf.init(1);
    defer small.free();
    _ = small.extend(small.cap - 5);
    small.print("{s}{s}", .{ "abc", "defg" }); // cut at capacity, as add cuts
    try std.testing.expectEqualStrings("abcde", small.items()[small.cap - 5 ..]);
}
