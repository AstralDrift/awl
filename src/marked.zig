const std = @import("std");
const Buf = @import("buf.zig").Buf;

const slash: u8 = 0xFF;
const message_end: u8 = 0;
const first_reserved = slash;
const not_utf8: u8 = 0xF8;

pub const Source = enum { typed, pasted };

pub fn enter(text: []u8, source: Source) Text {
    for (text) |*c| {
        if (c.* == message_end or c.* >= first_reserved) {
            c.* = not_utf8;
        } else if (c.* == '/' and source == .pasted) c.* = slash;
    }
    return .{ .bytes = text };
}

pub fn shown(c: u8) u8 {
    return if (c == slash) '/' else c;
}

pub fn isPasted(c: u8) bool {
    return c == slash;
}

pub const Text = struct {
    bytes: []const u8,

    pub fn addPlain(self: Text, out: *Buf) void {
        for (self.bytes) |c| if (c == message_end) out.add("\n\n") else out.byte(shown(c));
    }

    pub fn hasPasted(self: Text) bool {
        return std.mem.indexOfScalar(u8, self.bytes, slash) != null;
    }

    pub fn isPlain(self: Text) bool {
        return std.mem.indexOfAny(u8, self.bytes, &.{ slash, message_end }) == null;
    }

    pub fn looksLike(self: Text, plain: []const u8) bool {
        if (self.bytes.len != plain.len) return false;
        for (self.bytes, plain) |a, b| if (shown(a) != b) return false;
        return true;
    }

    pub fn messages(self: Text) std.mem.SplitIterator(u8, .scalar) {
        return std.mem.splitScalar(u8, self.bytes, message_end);
    }
};

pub fn addMessage(joined: *Buf, message: Text) void {
    if (joined.len > 0) joined.byte(message_end);
    joined.add(message.bytes);
}

test "marked: pasted slashes come out as slashes, and the marks' own bytes never come in" {
    const t = std.testing;
    var out = Buf.init(4096);
    defer out.free();
    var typed = "a/b \xff\x00 ".*;
    var pasted = "/c \xff".*;
    var joined = Buf.init(4096);
    defer joined.free();
    addMessage(&joined, enter(&typed, .typed));
    try t.expect((Text{ .bytes = joined.items() }).isPlain());
    addMessage(&joined, enter(&pasted, .pasted));
    const both = Text{ .bytes = joined.items() };
    try t.expect(both.hasPasted() and !both.isPlain());
    both.addPlain(&out);
    try t.expectEqualStrings("a/b \xf8\xf8 \n\n/c \xf8", out.items());
    var it = both.messages();
    try t.expectEqualStrings(&typed, it.next().?);
    const last = Text{ .bytes = it.next().? };
    try t.expect(it.next() == null and isPasted(last.bytes[0]));
    try t.expect(last.looksLike("/c \xf8") and !last.looksLike("/d \xf8"));
}
