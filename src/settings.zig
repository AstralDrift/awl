const std = @import("std");
const sys = @import("sys.zig");
const sandbox = @import("sandbox.zig");
const mcp = @import("mcp.zig");
const usage = @import("main.zig").help;

const file_max = 16 << 10;
const lines_max = 256;

pub var path: []const u8 = "";
pub var trouble: []const u8 = "";
pub var unused: []const u8 = "";
pub var env_at_start: Env = &.{};

const Env = @TypeOf(sys.envp);
var path_b: [4200]u8 = undefined;
var message_b: [9000]u8 = undefined;
var text_b: [file_max + 1]u8 = undefined;
var entries_b: [file_max + lines_max]u8 = undefined;

pub const Setting = struct { name: []const u8, value: []const u8 };
pub const Line = union(enum) { nothing, setting: Setting, wrong: []const u8 };

pub noinline fn load(root: []const u8) void {
    env_at_start = sys.envp;
    if (sys.getenv("AWL_SETTINGS")) |v| if (v.len > 0) {
        if (!std.mem.eql(u8, v, "off")) trouble = say("AWL_SETTINGS takes only off (awl then does not read its settings file), not \"{s}\"", .{v});
        return;
    };
    path = sys.configPath(&path_b, "awl/settings");
    if (path.len == 0 or !sys.exists(path)) return;
    sandbox.judge(root);
    mcp.hide();
    if (mcp.replaceable(path)) |why| {
        unused = say("{s} not used: {s} (docs/settings.md)", .{ path, why });
        return;
    }
    const text = read() orelse return;
    var found: [lines_max]Setting = undefined;
    const settings = parse(text, &found) orelse return;
    merge(settings);
}

fn say(comptime f: []const u8, a: anytype) []const u8 {
    return std.fmt.bufPrint(&message_b, f, a) catch "awl's settings file cannot be used";
}

fn read() ?[]const u8 {
    if (!sandbox.plainFile(path)) {
        trouble = say("{s} is not a file", .{path});
        return null;
    }
    const text = sys.readFile(path, &text_b) catch {
        trouble = say("cannot read {s} ({s})", .{ path, @tagName(sys.last_errno) });
        return null;
    };
    if (text.len > file_max) {
        trouble = say("{s} is over {d} KB", .{ path, file_max >> 10 });
        return null;
    }
    return text;
}

pub fn current() []const u8 {
    if (path.len == 0 or unused.len > 0 or trouble.len > 0 or !sys.exists(path)) return "";
    return read() orelse "";
}

fn parse(text: []const u8, found: *[lines_max]Setting) ?[]const Setting {
    var n: usize = 0;
    var number: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        number += 1;
        const s = switch (lineOf(raw)) {
            .nothing => continue,
            .setting => |s| s,
            .wrong => |why| {
                trouble = say("{s}, line {d}: {s}", .{ path, number, why });
                return null;
            },
        };
        const why = if (!known(s.name)) "awl has no such setting" else if (std.mem.eql(u8, s.name, "AWL_SETTINGS")) "only the environment can set it" else if (valueOf(s.name, found[0..n]) != null) "it is set twice" else if (n == found.len) "too many settings" else "";
        if (why.len > 0) {
            trouble = say("{s}, line {d}: {s}: {s}", .{ path, number, s.name, why });
            return null;
        }
        found[n] = s;
        n += 1;
    }
    return found[0..n];
}

pub fn lineOf(raw: []const u8) Line {
    const blank = " \t\r";
    var line = std.mem.trim(u8, raw, blank);
    if (line.len == 0 or line[0] == '#') return .nothing;
    for (line) |c| if (c < 32 and c != '\t' or c == 127) return .{ .wrong = "a control character" };
    if (std.mem.startsWith(u8, line, "export ")) line = std.mem.trimStart(u8, line["export ".len..], blank);
    const shape = "not NAME=value, with no space around the =";
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return .{ .wrong = shape };
    const name = line[0..eq];
    if (name.len == 0) return .{ .wrong = shape };
    for (name) |c| if (!nameChar(c)) return .{ .wrong = shape };
    const value = line[eq + 1 ..];
    if (value.len == 0) return .{ .setting = .{ .name = name, .value = value } };
    if (value[0] == '"' or value[0] == '\'') {
        if (value.len < 2 or value[value.len - 1] != value[0]) return .{ .wrong = "a quote that the line does not end with" };
        return .{ .setting = .{ .name = name, .value = value[1 .. value.len - 1] } };
    }
    if (std.mem.indexOfAny(u8, value[0..1], blank ++ "#") != null) return .{ .wrong = shape };
    if (std.mem.indexOf(u8, value, " #") != null or std.mem.indexOf(u8, value, "\t#") != null) return .{ .wrong = "a comment needs a line of its own (or put the value in quotes)" };
    return .{ .setting = .{ .name = name, .value = value } };
}

fn nameChar(c: u8) bool {
    return std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_';
}

fn known(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "AWL_") and !std.mem.eql(u8, name, "NO_COLOR")) return false;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, usage, from, name)) |at| {
        const end = at + name.len;
        if (!nameChar(usage[at - 1]) and !nameChar(usage[end])) return true;
        from = end;
    }
    return false;
}

fn valueOf(name: []const u8, settings: []const Setting) ?[]const u8 {
    for (settings) |s| if (std.mem.eql(u8, s.name, name)) return s.value;
    return null;
}

fn applies(s: Setting, settings: []const Setting) bool {
    if (sys.getenv(s.name) != null) return false;
    inline for (.{ "AWL_", "AWL_ADVISOR_" }) |p| {
        const key = p ++ "KEY";
        const cmd = p ++ "KEY_CMD";
        const url = p ++ "URL";
        if (std.mem.eql(u8, s.name, key) or std.mem.eql(u8, s.name, cmd)) {
            if (sys.getenv(key) != null or sys.getenv(cmd) != null) return false;
            const theirs = sys.getenv(url) orelse return true;
            return std.mem.eql(u8, theirs, valueOf(url, settings) orelse return true);
        }
    }
    return true;
}

fn merge(settings: []const Setting) void {
    const all = std.heap.page_allocator.alloc(?[*:0]const u8, settings.len + sys.envp.len + 1) catch {
        trouble = say("no memory for {s}", .{path});
        return;
    };
    var n: usize = 0;
    var used: usize = 0;
    for (settings) |s| if (applies(s, settings)) {
        const entry = std.fmt.bufPrintZ(entries_b[used..], "{s}={s}", .{ s.name, s.value }) catch unreachable;
        used += entry.len + 1;
        all[n] = entry.ptr;
        n += 1;
    };
    for (sys.envp) |e| {
        all[n] = e;
        n += 1;
    }
    all[n] = null;
    sys.envp = @ptrCast(all[0..n]);
}

pub fn inShell(name: []const u8) bool {
    const now = sys.envp;
    defer sys.envp = now;
    sys.envp = env_at_start;
    return sys.getenv(name) != null;
}

pub fn stopsCommand(root: []const u8) bool {
    load(root);
    const said = if (trouble.len > 0) trouble else unused;
    if (said.len > 0) for ([_][]const u8{ "awl: ", @import("fit.zig").row(said, std.math.maxInt(usize)), "\n" }) |s| sys.show(sys.stderr, s);
    return trouble.len > 0;
}

const t = std.testing;

fn expectSetting(name: []const u8, value: []const u8, line: []const u8) !void {
    const s = lineOf(line).setting;
    try t.expectEqualStrings(name, s.name);
    try t.expectEqualStrings(value, s.value);
}

test "a line is a setting as a shell's startup file has it, a comment or a mistake" {
    try expectSetting("AWL_URL", "http://h:1/v1?a=b#c", "AWL_URL=http://h:1/v1?a=b#c");
    try expectSetting("AWL_KEY_CMD", "pass show 'a b' | head -1", "  export AWL_KEY_CMD=\"pass show 'a b' | head -1\"\r");
    try expectSetting("AWL_KEY_CMD", "gcloud auth print-access-token", "AWL_KEY_CMD=gcloud auth print-access-token  ");
    try expectSetting("AWL_X", "a # b", "AWL_X='a # b'");
    try expectSetting("AWL_SYSTEM", "", "AWL_SYSTEM=");
    for ([_][]const u8{ "", "  ", "# AWL_KEY=x", "\r" }) |l| try t.expect(lineOf(l) == .nothing);
    for ([_][]const u8{ "AWL_URL", "=x", "AWL_URL = x", "AWL_URL= x", "awl_url=x", "sk-abc=", "AWL_URL=x # mine", "AWL_URL=\"x\" # mine", "AWL_URL=\"x", "AWL_URL=\"", "AWL_URL=a\x1b[2J", "AWL_URL=a\x00b" }) |l| {
        errdefer std.debug.print("{s}\n", .{l});
        try t.expect(lineOf(l) == .wrong);
    }
}

test "the settings awl -h names are known, and nothing else" {
    for ([_][]const u8{ "AWL_URL", "AWL_KEY", "AWL_KEY_CMD", "AWL_MODE", "AWL_MODEL", "AWL_SANDBOX", "AWL_SETTINGS", "NO_COLOR" }) |n| try t.expect(known(n));
    for ([_][]const u8{ "AWL_UR", "AWL_URLS", "AWL_", "PATH", "HOME", "FILE", "UNIX_TIME", "LD_PRELOAD" }) |n| try t.expect(!known(n));
}

test "what is wrong names the line and never what may be a key" {
    defer trouble = "";
    path = "/c/awl/settings";
    defer path = "";
    var found: [lines_max]Setting = undefined;
    const cases = [_][2][]const u8{
        .{ "# mine\n\nsk-secret\n", "/c/awl/settings, line 3: not NAME=value, with no space around the =" },
        .{ "AWL_KEY=sk-secret\nAWL_KEYS=sk-secret", "/c/awl/settings, line 2: AWL_KEYS: awl has no such setting" },
        .{ "AWL_KEY=sk-secret\nAWL_KEY=sk-secret2", "/c/awl/settings, line 2: AWL_KEY: it is set twice" },
    };
    for (cases) |c| {
        try t.expect(parse(c[0], &found) == null);
        try t.expectEqualStrings(c[1], trouble);
    }
}

fn mergedKey(env: Env, text: []const u8) !?[]const u8 {
    var found: [lines_max]Setting = undefined;
    sys.envp = env;
    merge(parse(text, &found).?);
    try t.expect(@as([*]const ?[*:0]const u8, @ptrCast(sys.envp.ptr))[sys.envp.len] == null);
    return sys.getenv("AWL_KEY") orelse sys.getenv("AWL_KEY_CMD");
}

test "the environment wins, and a key goes only to the server the file gives it for" {
    const was = sys.envp;
    defer sys.envp = was;
    const file = "AWL_URL=http://a\nAWL_KEY=k\nAWL_MODE=ask\n";
    try t.expectEqualStrings("k", (try mergedKey(&.{"AWL_MODE=plan"}, file)).?);
    try t.expectEqualStrings("plan", sys.getenv("AWL_MODE").?);
    try t.expectEqualStrings("http://a", sys.getenv("AWL_URL").?);
    try t.expectEqualStrings("k", (try mergedKey(&.{"AWL_URL=http://a"}, file)).?);
    try t.expectEqualStrings("k", (try mergedKey(&.{"AWL_URL=http://b"}, "AWL_KEY=k")).?);
    try t.expect(try mergedKey(&.{"AWL_URL=http://b"}, file) == null);
    try t.expectEqualStrings("ask", sys.getenv("AWL_MODE").?);
    try t.expectEqualStrings("theirs", (try mergedKey(&.{"AWL_KEY_CMD=theirs"}, file)).?);
    try t.expectEqualStrings("", (try mergedKey(&.{"AWL_KEY="}, file)).?);
    _ = try mergedKey(&.{"AWL_ADVISOR_URL=http://b"}, "AWL_ADVISOR_URL=http://a\nAWL_ADVISOR_KEY=k");
    try t.expect(sys.getenv("AWL_ADVISOR_KEY") == null);
}
