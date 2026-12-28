const std = @import("std");
const t = std.testing;
const Buf = @import("buf.zig").Buf;
const gonames = @import("gonames.zig");

fn expectNames(want: []const u8, path: []const u8, text: []const u8) !void {
    var out = Buf.init(64 << 10);
    defer out.free();
    var m = gonames.Message{ .out = &out };
    m.file(path, text);
    m.end();
    const end = std.mem.indexOf(u8, out.items(), "\nAfter that give your final answer again, all of it.") orelse out.len;
    const list = if (std.mem.indexOf(u8, out.items(), "\n- ")) |at| out.items()[at + 1 .. end] else out.items();
    try t.expectEqualStrings(want, list);
}

test "every kind of top-level name is found: func, type, var and const, alone, in lists and in groups" {
    try expectNames("- p/mux_test.go: TestMuxGo, helper, Gen, T, U, a, b, c, V, W, X, one, two, three, four", "p/mux_test.go",
        \\package mux
        \\import ( "testing"; alias "x/y" )
        \\func TestMuxGo(t *testing.T) { var inner = 1; type local int; const k = 2 }
        \\func helper() (a int, err error) {
        \\    func() {}()
        \\    return
        \\}
        \\func Gen[K comparable, V2 any](k K) {}
        \\func (s *T) TestMethod() {}
        \\type T struct { field int; other string }
        \\type U = func(x int) error
        \\var a, b = 1, 2
        \\const c = 3
        \\type (
        \\    V struct {
        \\        inV int
        \\    }
        \\    W[P any] interface {
        \\        inW()
        \\    }; X int
        \\)
        \\var (
        \\    one, two = f(func() int {
        \\        notMine := 1
        \\        return notMine
        \\    }), 1 +
        \\        notOne
        \\    three map[string]int
        \\)
        \\const ( four = iota )
    );
}

test "words in comments, strings and runes are not names" {
    try expectNames("- mux_test.go: real, last", "mux_test.go", "package mux\n// func no() {}\n/* {\nfunc no() {}\n*/\nvar real = `\nfunc no() {}\n{ \"`\n" ++
        "var muxA = \"{ \\\" {\"\nvar muxB = '{'\nvar muxC = '\\''\nvar muxD = '\"' /* { */\nfunc last() {}\n");
    try expectNames("- mux_test.go: a", "mux_test.go", "var a = \"open");
    try expectNames("- mux_test.go: a", "mux_test.go", "var a = \"\\");
    try expectNames("", "mux_test.go", "/*");
}

test "names that must stay, and tests with an underscore, are left out" {
    try expectNames("", "mux_test.go", "func TestMain(m *testing.M) {}\nfunc init() {}\nfunc main() {}\nvar _ = 1\nvar _, _ = f()\n" ++
        "func TestMux_Stops() {}\nfunc BenchmarkOther_Case() {}\nfunc FuzzMux_X() {}\nfunc ExampleMux_x() {}\n");
    try expectNames("- mux_test.go: Test, TestMux, BenchmarkMux, FuzzMux, Testing_x, Test_type", "mux_test.go", "func Test() {}\nfunc TestMux() {}\nfunc BenchmarkMux() {}\nfunc FuzzMux() {}\n" ++
        "func Testing_x() {}\ntype Test_type int\n");
}

test "an example is named after what it documents, and export_test.go exports: both are left out" {
    try expectNames("- mux_test.go: Examples, ExampleType", "mux_test.go", "func Example() {}\nfunc ExampleMux() {}\nfunc ExampleMux_Stop() {}\nfunc Examples() {}\ntype ExampleType int\n");
    try expectNames("", "a/export_test.go", "var Parse = parse\nfunc TestParse() {}\n");
    try expectNames("- a/my_export_test.go: Parse", "a/my_export_test.go", "var Parse = parse\n");
}

test "a system or processor that ends a file's name is not part of the subject" {
    for ([_][]const u8{ "queue_linux_test.go", "queue_arm64_test.go", "queue_windows_amd64_test.go" }) |f| {
        var b: [80]u8 = undefined;
        try expectNames(try std.fmt.bufPrint(&b, "- {s}: other", .{f}), f, "var queueFixture, queueLinux, other = 1, 2, 3\n");
    }
    try expectNames("- linux_test.go: queue", "linux_test.go", "var queue, linuxFixture = 1, 2\n");
    try expectNames("- amd64_linux_x_test.go: amd64", "amd64_linux_x_test.go", "var amd64, amd64LinuxX = 1, 2\n");
}

test "a helper is fine when it starts with the subject of its file in lower case" {
    try expectNames("- mux_test.go: MuxGate, gate, mu", "mux_test.go", "type muxGate int\ntype MuxGate int\nvar gate, mu, mux int\n");
    try expectNames("- a/retry_queue_test.go: retryFixture, retry_queueX", "a/retry_queue_test.go", "func retryQueueFixture() {}\nfunc retryFixture() {}\nfunc retry_queueX() {}\n");
    try expectNames("", "url_id_test.go", "var urlIDFixture = 1\n");
    try expectNames("", "2fa_test.go", "var code = 1\n");
}

test "the message: its text once, a line for each file that has such names, and a list that says where it is cut" {
    var out = Buf.init(64 << 10);
    defer out.free();
    var m = gonames.Message{ .out = &out };
    m.file("fine_test.go", "func TestFine_X() {}\n");
    try t.expectEqual(0, out.len);
    m.file("a\nb_test.go", "func TestA() {}\n");
    var text = Buf.init(64 << 10);
    defer text.free();
    for (0..gonames.most_names + 1) |i| text.print("func help{d}() {{}}\n", .{i});
    m.file("c_test.go", text.items());
    m.file("d_test.go", "var x = 1\n");
    m.end();
    try t.expectEqual(1, std.mem.count(u8, out.items(), "Before this is finished"));
    try t.expect(std.mem.indexOf(u8, out.items(), "twice in a name.\n- a b_test.go: TestA\n- c_test.go: help0, help1, ") != null);
    try t.expect(std.mem.endsWith(u8, out.items(), ", help58\n(the list is cut here: 3 more names in the test files you added need the same)\nAfter that give your final answer again, all of it."));
}
