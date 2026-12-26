const std = @import("std");
const sys = @import("sys.zig");
const sandbox = @import("sandbox.zig");
const mcp = @import("mcp.zig");
const usage = @import("main.zig").help;

pub const default_url = "http://127.0.0.1:12434";
const file_max = 16 << 10;
const lines_max = 256;

pub var path: []const u8 = "";
pub var trouble: []const u8 = "";
pub var unused: []const u8 = "";
pub var off = false;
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
    path = sys.configPath(&path_b, "awl/settings");
    if (sys.getenv("AWL_SETTINGS")) |v| if (v.len > 0) {
        off = std.mem.eql(u8, v, "off");
        if (!off) trouble = say("AWL_SETTINGS takes only off (awl then does not read its settings file), not \"{s}\"", .{v});
        if (!off) {
            path = "";
            return;
        }
    };
    if (off or path.len == 0 or !sys.exists(path)) return;
    sandbox.judge(root);
    mcp.hide();
    if (mcp.replaceable(path)) |why| {
        unused = say("{s} not used: {s} (docs/settings.md)", .{ path, why });
        return;
    }
    apply(read() orelse return);
}

pub fn apply(text: []const u8) void {
    var found: [lines_max]Setting = undefined;
    merge(parse(text, &found) orelse return);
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
    if (off or path.len == 0 or unused.len > 0 or trouble.len > 0 or !sys.exists(path)) return "";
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
            const own = valueOf(url, settings);
            const now = sys.getenv(url) orelse own orelse sys.getenv("AWL_URL");
            const base = valueOf("AWL_URL", settings) orelse default_url;
            return std.mem.eql(u8, now orelse base, own orelse base);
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
