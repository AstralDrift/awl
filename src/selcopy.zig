//! Copy on select. Inline, awl leaves the mouse to the terminal, so its wheel scrollback and its
//! selection keep working, and a highlight only fills PRIMARY. On Wayland a child,
//! `wl-paste --primary --watch wc -c`, prints one line per PRIMARY change anywhere on the desktop:
//! the byte count, never the text. A change made while awl's terminal has the focus is read
//! (`wl-paste --primary`) and put on the clipboard. AWL_COPY_SELECT=off starts no child.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const Buf = @import("buf.zig").Buf;
const agents = @import("agents.zig");
const image = @import("image.zig");

/// The watcher's stdout (-1: none). Waits poll it (sys.event_fd) and call `ready`.
pub var fd: sys.fd_t = -1;
var pid: linux.pid_t = 0;
var lines: usize = 0; // change lines read; the first is the selection there was at start
var part: [32]u8 = undefined; // a line not yet ended
var part_n: usize = 0;

/// A larger selection is not copied (OSC 52 sends it base64 through the terminal).
pub const max_bytes = 4 << 20;

/// Is copy on select on? AWL_COPY_SELECT=off turns it off.
pub fn enabled() bool {
    const v = sys.getenv("AWL_COPY_SELECT") orelse return true;
    return !std.mem.eql(u8, v, "off");
}

/// Start the watcher: Wayland only, and only when wl-paste and wc are in a system folder
/// (sys.systemTool, never PATH).
pub fn start() void {
    if (fd >= 0 or !enabled() or sys.getenv("WAYLAND_DISPLAY") == null) return;
    var pb: [4096]u8 = undefined;
    var wb: [4096]u8 = undefined;
    const exe = sys.systemTool("wl-paste", &pb) orelse return;
    const wc = sys.systemTool("wc", &wb) orelse return;
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) {
        sys.close(p[0]);
        sys.close(p[1]);
        return;
    }
    if (rc == 0) {
        _ = linux.setsid(); // out of the terminal's group: its Ctrl-C is for awl
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.TERM), 0, 0, 0); // dies with awl
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(p[1], 1);
        _ = linux.dup2(@intCast(devnull), 2);
        _ = linux.fcntl(1, linux.F.SETFL, 0); // blocking for the child
        sys.unblockAll();
        var env: [1024]?[*:0]const u8 = undefined;
        const argv = [_:null]?[*:0]const u8{ exe.ptr, "--primary", "--watch", wc.ptr, "-c" };
        _ = linux.execve(exe.ptr, &argv, sys.childEnvp(sys.envp, &env));
        linux.exit_group(127);
    }
    sys.close(p[1]);
    fd = p[0];
    pid = @intCast(rc);
    lines = 0;
    part_n = 0;
}

/// Stop the watcher (awl is leaving).
pub fn stop() void {
    if (fd < 0) return;
    sys.close(fd);
    fd = -1;
    _ = linux.kill(pid, .TERM);
    var st: u32 = 0;
    while (linux.errno(linux.wait4(pid, &st, 0, null)) == .INTR) {}
}

/// Should a selection made now be copied? Only while awl's terminal has the focus. Before any
/// focus report (kitty sends none until the focus changes) the terminal awl was just started from
/// counts as focused, except under tmux or screen, which forward reports only when asked to
/// (`focus-events on`): there a selection in another window must not reach the clipboard.
pub fn wanted(focus: agents.Focus, multiplexer: bool) bool {
    return focus == .in or (focus == .unknown and !multiplexer);
}

/// The watcher has output: read it. True with the selection in `out` when one changed while
/// awl's terminal had the focus.
pub fn ready(out: *Buf) bool {
    var b: [256]u8 = undefined;
    var copy = false;
    while (true) {
        const rc = linux.read(fd, &b, b.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => break,
            else => {
                stop();
                break;
            },
        }
        if (rc == 0) { // the watcher is gone (no compositor): no copy on select from here on
            stop();
            break;
        }
        if (feed(b[0..rc])) copy = true;
    }
    if (!copy or !wanted(agents.focus, sys.getenv("TMUX") != null or sys.getenv("STY") != null)) return false;
    var eb: [4096]u8 = undefined;
    const exe = sys.systemTool("wl-paste", &eb) orelse return false;
    const argv = [_:null]?[*:0]const u8{ exe.ptr, "--primary", "--no-newline", "--type", "text" };
    return image.capture(&argv, out, max_bytes) and out.len > 0;
}

/// The watcher's output, one byte count per line: true when a line ended that names a new
/// selection worth copying (not the one there was at start, not a cleared one, not too large).
fn feed(data: []const u8) bool {
    var copy = false;
    for (data) |c| {
        if (c != '\n') {
            if (part_n < part.len) part[part_n] = c;
            part_n += 1;
            continue;
        }
        const size = std.fmt.parseInt(usize, std.mem.trim(u8, part[0..@min(part_n, part.len)], " \t"), 10) catch 0;
        part_n = 0;
        lines += 1;
        if (lines > 1 and size > 0 and size <= max_bytes) copy = true;
    }
    return copy;
}

/// Lines in a copied text, for the hint.
pub fn lineCount(t: []const u8) usize {
    return std.mem.count(u8, std.mem.trimEnd(u8, t, "\n"), "\n") + 1;
}

const tt = std.testing;

test "wanted: focus in copies; unknown only outside tmux or screen; out never" {
    try tt.expect(wanted(.in, false));
    try tt.expect(wanted(.in, true));
    try tt.expect(wanted(.unknown, false));
    try tt.expect(!wanted(.unknown, true));
    try tt.expect(!wanted(.out, false));
    try tt.expect(!wanted(.out, true));
}

test "feed: the selection at start, a cleared one and a huge one are not copied" {
    lines = 0;
    part_n = 0;
    try tt.expect(!feed("12\n")); // there at start
    try tt.expect(!feed("0\n")); // cleared
    try tt.expect(!feed("7"));
    try tt.expect(feed("\n")); // a line split over two reads
    try tt.expect(!feed("99999999\n"));
    try tt.expect(feed("3\n0\n"));
    try tt.expectEqual(@as(usize, 6), lines);
}

test "lineCount" {
    try tt.expectEqual(@as(usize, 1), lineCount("one"));
    try tt.expectEqual(@as(usize, 2), lineCount("one\ntwo\n"));
}
