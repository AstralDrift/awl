const std = @import("std");
const sys = @import("sys.zig");
const sandbox = @import("sandbox.zig");
const session = @import("session.zig");
const tools = @import("tools.zig");
const Buf = @import("buf.zig").Buf;
const under = sandbox.under;

pub const Place = enum {
    unknown,
    top,
    home,
    above_home,
    state,
    opened,

    pub fn said(p: Place) []const u8 {
        return switch (p) {
            .unknown => "a folder that awl cannot find is the project here",
            .top => "/ is the project here",
            .home => "your home folder is the project here",
            .above_home => "a folder that holds your home folder is the project here",
            .state => "awl's own state folder is the project here",
            .opened => "AWL_SANDBOX_WRITE opens your home folder here",
        };
    }
};

pub var place: ?Place = null;
var above_cwd = false;
pub var defaulted = false;

pub const Said = struct { mode: tools.Mode, safe: bool = false, defaulted: bool = false, above_cwd: bool = false };

pub fn describe(out: *Buf, p: Place, s: Said) void {
    if (s.mode == .plan) return;
    out.print("{s}{s}: ", .{ p.said(), if (s.above_cwd) " (it has a .git)" else "" });
    if (s.defaulted) out.add("awl starts in Supervised, so ");
    out.add(switch (s.mode) {
        .ask => "each file change and command needs your yes",
        .edits => "file changes run without asking, commands need your yes",
        .auto, .full, .plan => "file changes and commands run without asking",
    });
    if (s.safe and (s.mode == .ask or s.mode == .edits)) out.add(", but approve safe is on: builds, installs and other commands on its list run without asking, and can do whatever the build files here say");
    out.add(". What runs can change any of your files there, also what your shell starts next time, and /undo may not bring them back");
}

pub fn warning(out: *Buf) void {
    describe(out, place orelse return, .{ .mode = tools.mode, .safe = tools.approve_safe and sandbox.on, .defaulted = defaulted and tools.mode == .ask, .above_cwd = above_cwd });
}

pub fn refusal(out: *Buf, p: Place, command: []const u8) void {
    out.print("{s} stopped before its first request: {s}{s}, so awl starts in Supervised, and nobody can answer its questions this way. ", .{ command, p.said(), if (above_cwd) " (it has a .git)" else "" });
    out.add(if (p == .opened) "Name a smaller folder there" else "Start it in a project of its own");
    out.add(", or choose a mode: with AWL_MODE=auto file changes and commands run without asking, and what runs can change any of your files there; with AWL_MODE=plan files are read-only (docs/safety.md)");
}

fn opensHome(folder: []const u8, project: []const u8, homes: []const []const u8) bool {
    const p = std.mem.trimEnd(u8, folder, "/");
    if (p.len == 0 or p[0] != '/') return false;
    const already_open = under(p, project) or under(p, "/tmp");
    if (already_open) return false;
    var b: [4096]u8 = undefined;
    const real = sandbox.resolve(p, &b);
    for (homes) |h| if (under(h, real)) return true;
    return false;
}

fn placeOf(project: []const u8, homes: []const []const u8, state: []const u8) ?Place {
    if (project.len == 0 or project[0] != '/') return .unknown;
    if (std.mem.eql(u8, project, "/")) return .top;
    for (homes) |h| if (under(h, project)) return if (h.len == project.len) .home else .above_home;
    if (state.len == 0) return null;
    if (under(project, state)) return .state;
    const usual = "/.local/state/awl";
    for (homes) |h| if (state.len == h.len + usual.len and std.mem.startsWith(u8, state, h) and std.mem.endsWith(u8, state, usual) and under(state, project)) return .state;
    return null;
}

pub fn find(project: []const u8) void {
    var users_b: [64 << 10]u8 = undefined;
    var state_b: [4096]u8 = undefined;
    var resolved: [4][4096]u8 = undefined;
    const users = sys.readFile("/etc/passwd", &users_b) catch "";
    const sessions = session.dirPath(&state_b) orelse "";
    const state = std.fs.path.dirname(sessions) orelse "";
    const paths = [_][]const u8{ project, sys.getenv("HOME") orelse "", sandbox.accountHome(users, std.os.linux.getuid()), state };
    var real: [4][]const u8 = undefined;
    for (paths, &resolved, &real) |p, *b, *r| r.* = if (p.len > 0 and p[0] == '/') sandbox.resolve(p, b) else "";
    place = placeOf(real[0], real[1..3], real[3]);
    above_cwd = place != null and !std.mem.eql(u8, project, tools.workdir());
    var folders = std.mem.splitScalar(u8, sys.getenv("AWL_SANDBOX_WRITE") orelse "", ':');
    while (folders.next()) |f| if (place == null and opensHome(f, real[0], real[1..3])) {
        place = .opened;
    };
}

test "personal: the project is or holds the home folder, or is awl's state folder; ordinary projects are not" {
    const t = std.testing;
    const homes = [_][]const u8{ "/home/u", "/home/u" };
    const state = "/home/u/.local/state/awl";
    for ([_]struct { []const u8, ?Place }{
        .{ "/home/u", .home },
        .{ "/home", .above_home },
        .{ "/", .top },
        .{ "", .unknown },
        .{ ".", .unknown },
        .{ state, .state },
        .{ state ++ "/sessions/undo", .state },
        .{ "/home/u/.local/state", .state },
        .{ "/home/u/.local", .state },
        .{ "/home/u/p", null },
        .{ "/home/u/.local/share/p", null },
        .{ "/home/user", null },
        .{ "/home/u2", null },
        .{ "/hom", null },
        .{ "/srv/p", null },
        .{ state ++ "-notes", null },
    }) |c| t.expectEqual(c[1], placeOf(c[0], &homes, state)) catch |e| {
        std.debug.print("{s}\n", .{c[0]});
        return e;
    };
    try t.expectEqual(null, placeOf("/home/u/p", &homes, "/home/u/p/.state/awl"));
    try t.expectEqual(null, placeOf("/srv/p", &homes, "/srv/p/.local/state/awl"));
    try t.expectEqual(.state, placeOf("/srv/p/.state/awl", &homes, "/srv/p/.state/awl"));
    try t.expectEqual(.home, placeOf("/srv/a", &.{ "/home/u", "/srv/a" }, ""));
    try t.expectEqual(.home, placeOf("/home/u", &.{ "", "/home/u" }, ""));
    try t.expectEqual(null, placeOf("/srv/a", &.{ "", "" }, ""));
}

test "personal: a folder that AWL_SANDBOX_WRITE opens counts when it is or holds the home folder" {
    const t = std.testing;
    const homes = [_][]const u8{ "/home/nobody-here", "" };
    for ([_]struct { []const u8, bool }{
        .{ "/home/nobody-here", true },
        .{ "/home/nobody-here/", true },
        .{ "/home", true },
        .{ "/home/nobody-here/code", false },
        .{ "/home/nobody-here2", false },
        .{ "/srv", false },
        .{ "/", false },
        .{ "", false },
        .{ "~", false },
        .{ "../..", false },
        .{ "/tmp", false },
    }) |c| t.expectEqual(c[1], opensHome(c[0], "/srv/p", &homes)) catch |e| {
        std.debug.print("{s}\n", .{c[0]});
        return e;
    };
    try t.expect(!opensHome("/tmp", "/srv/p", &.{"/tmp/scratch"}));
}

test "personal: what stops awl -p names the reason and the ways on" {
    const t = std.testing;
    var b = Buf.init(4096);
    defer b.free();
    for ([_]struct { Place, []const u8 }{ .{ .home, "your home folder is the project here, so awl starts in Supervised" }, .{ .opened, "Name a smaller folder there" } }) |c| {
        b.reset();
        refusal(&b, c[0], "awl -p");
        for ([_][]const u8{ "awl -p stopped before its first request: ", c[1], "AWL_MODE=auto", "AWL_MODE=plan" }) |w| try t.expect(std.mem.indexOf(u8, b.items(), w) != null);
    }
}

test "personal: the warning fits the mode, and never says that everything asks while approve safe is on" {
    const t = std.testing;
    var b = Buf.init(4096);
    defer b.free();
    const has = struct {
        fn f(o: *Buf, s: Said, want: []const u8) !bool {
            o.reset();
            describe(o, .home, s);
            return std.mem.indexOf(u8, o.items(), want) != null;
        }
    }.f;
    for ([_]tools.Mode{ .ask, .edits, .auto, .full }) |m| try t.expect(try has(&b, .{ .mode = m }, "your home folder is the project here: ") and try has(&b, .{ .mode = m }, "/undo may not bring them back"));
    try t.expect(try has(&b, .{ .mode = .ask }, "each file change and command needs your yes. "));
    for ([_]tools.Mode{ .auto, .full }) |m| try t.expect(try has(&b, .{ .mode = m }, "commands run without asking") and !try has(&b, .{ .mode = m }, "needs your yes"));
    for ([_]tools.Mode{ .ask, .edits }) |m| try t.expect(try has(&b, .{ .mode = m, .safe = true }, "but approve safe is on: builds") and !try has(&b, .{ .mode = m }, "approve safe"));
    try t.expect(try has(&b, .{ .mode = .ask, .defaulted = true }, ": awl starts in Supervised, so each"));
    try t.expect(try has(&b, .{ .mode = .ask, .above_cwd = true }, "(it has a .git)"));
    _ = try has(&b, .{ .mode = .plan, .safe = true }, "");
    try t.expectEqual(0, b.len);
}
