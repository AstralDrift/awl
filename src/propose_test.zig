const std = @import("std");
const t = std.testing;
const propose = @import("propose.zig");
const Buf = @import("buf.zig").Buf;

test "title: the first line without its marks, for a plan with or without a heading" {
    try t.expectEqualStrings("Add a flag", propose.title("\n## Add a flag\n\nWhy: x"));
    try t.expectEqualStrings("One line", propose.title("One line"));
    try t.expectEqualStrings("", propose.title(" \n"));
}

test "same: only the blanks at the ends may differ" {
    try t.expect(propose.same("# A\nb", "\n# A\nb\n\n"));
    try t.expect(!propose.same("# A\nb", "# A\nb c"));
    try t.expect(!propose.same("# A\nb", "# A\n\nb"));
}

test "sayApproved: names what asks, and carries the plan only when the user edited it" {
    var b = Buf.init(4096);
    defer b.free();
    propose.sayApproved(&b, false, null);
    try t.expect(std.mem.startsWith(u8, b.items(), propose.approved_mark ++ ". Plan mode is off"));
    try t.expect(std.mem.indexOf(u8, b.items(), "asks the user") == null);
    try t.expect(std.mem.indexOf(u8, b.items(), propose.edited_mark) == null);
    b.reset();
    propose.sayApproved(&b, true, "# Mine\nstep");
    try t.expect(std.mem.indexOf(u8, b.items(), "each one asks the user") != null);
    try t.expect(std.mem.endsWith(u8, b.items(), propose.edited_mark ++ "# Mine\nstep"));
}

test "sayAgain: the user's words come last, and no words asks the model to find out" {
    var b = Buf.init(4096);
    defer b.free();
    propose.sayAgain(&b, true, "keep the old flag");
    try t.expect(std.mem.endsWith(u8, b.items(), ":\nkeep the old flag"));
    try t.expect(std.mem.indexOf(u8, b.items(), "Plan mode stays on") != null);
    b.reset();
    propose.sayAgain(&b, false, "");
    try t.expect(std.mem.indexOf(u8, b.items(), "did not say why") != null);
    try t.expect(std.mem.indexOf(u8, b.items(), "Plan mode stays on") == null);
}

test "without a session there is no plan file" {
    var b = Buf.init(4096);
    defer b.free();
    var pb: [600]u8 = undefined;
    try t.expectEqual(null, propose.filePath(&pb));
    try t.expect(!propose.keep("# A"));
    try t.expectEqual(propose.Kept.none, propose.readKept(&b));
}
