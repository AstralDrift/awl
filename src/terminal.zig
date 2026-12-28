const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const look = @import("look.zig");
const contain = @import("contain.zig");
const Buf = @import("buf.zig").Buf;

pub const paste_start = "\x1b[200~";
pub const paste_end = "\x1b[201~";

pub var fd: sys.fd_t = -1;
pub var continued = false;
pub var away = false;
pub var suspended = false;
pub var stops: usize = 0;
pub var log: *const fn ([]const u8) void = undefined;
var tty: sys.fd_t = sys.stdin;
var filled: sys.fd_t = -1;
var async_input = false;
var ours = false;
var gone = false;
var held = Buf.init(64 << 20);
var held_at: usize = 0;
var sorter = Sorter{};

pub fn start(orig: *const linux.termios, on_input: *const fn ([]const u8) void) sys.Error!void {
    sorter = .{
        .stop_key = orig.cc[@intFromEnum(linux.V.INTR)],
        .suspend_key = orig.cc[@intFromEnum(linux.V.SUSP)],
        .drops_output = !orig.lflag.NOFLSH,
    };
    log = on_input;
    filled = @intCast(try sys.check(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK)));
    const on_cont = linux.Sigaction{ .handler = .{ .handler = &contain.handler(wentOn) }, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART };
    _ = try sys.check(linux.sigaction(.CONT, &on_cont, null));
    if (openAgain()) |again| {
        tty = again;
        var act = linux.Sigaction{ .handler = .{ .handler = &contain.handler(arrived) }, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART };
        _ = try sys.check(linux.sigaction(.IO, &act, null));
        var set = linux.sigemptyset();
        linux.sigaddset(&set, .IO);
        _ = linux.sigprocmask(linux.SIG.UNBLOCK, &set, null);
        _ = try sys.check(linux.fcntl(tty, linux.F.SETOWN, @intCast(linux.getpid())));
        _ = try sys.check(linux.fcntl(tty, linux.F.SETFL, @as(u32, @bitCast(linux.O{ .NONBLOCK = true, .ASYNC = true }))));
        async_input = true;
    }
    fd = @intCast(try sys.check(linux.epoll_create1(linux.EPOLL.CLOEXEC)));
    for ([_]sys.fd_t{ tty, filled }) |from| {
        var ev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .fd = from } };
        _ = try sys.check(linux.epoll_ctl(fd, linux.EPOLL.CTL_ADD, from, &ev));
    }
}

fn openAgain() ?sys.fd_t {
    for ([_][]const u8{ "/proc/self/fd/0", "/dev/tty" }) |path| {
        const f = sys.open(path, .{ .NOCTTY = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch continue;
        if (device(f)) |d| if (d == device(sys.stdin)) return f;
        sys.close(f);
    }
    return null;
}

fn device(f: sys.fd_t) ?u32 {
    const TIOCGDEV = 0x80045432;
    var d: u32 = 0;
    return if (linux.errno(linux.ioctl(f, TIOCGDEV, @intFromPtr(&d))) == .SUCCESS) d else null;
}

pub fn kernelSignals(on: bool) bool {
    sorter.signals = on and async_input;
    sorter.stop_at = 0;
    return on and !async_input;
}

fn arrived(_: linux.SIG) void {
    const errno = sys.last_errno;
    defer sys.last_errno = errno;
    take();
}

fn wentOn(_: linux.SIG) void {
    const errno = sys.last_errno;
    defer sys.last_errno = errno;
    stops +%= 1;
    sys.screen_lost.store(true, .monotonic);
    continued = true;
    wake();
}

fn wake() void {
    const one: u64 = 1;
    _ = linux.write(filled, std.mem.asBytes(&one), @sizeOf(u64));
}

pub fn inFront() bool {
    var group: linux.pid_t = 0;
    return linux.errno(linux.tcgetpgrp(tty, &group)) != .SUCCESS or group == linux.getpgid(0);
}

pub fn regained() bool {
    const h = Hold.on();
    defer h.off();
    if (held.len == 0) empty();
    continued = false;
    const front = inFront();
    if (front == away) {
        var ev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .fd = tty } };
        _ = linux.epoll_ctl(fd, if (front) linux.EPOLL.CTL_ADD else linux.EPOLL.CTL_DEL, tty, &ev);
    }
    away = !front;
    if (away) continued = true;
    return front;
}

const Hold = struct {
    before: linux.sigset_t,

    fn on() Hold {
        var set = linux.sigemptyset();
        linux.sigaddset(&set, .IO);
        var h: Hold = undefined;
        _ = linux.sigprocmask(linux.SIG.BLOCK, &set, &h.before);
        return h;
    }

    fn off(h: *const Hold) void {
        _ = linux.sigprocmask(linux.SIG.SETMASK, &h.before, null);
    }
};

fn take() void {
    if (!ours or gone) return;
    var b: [4096]u8 = undefined;
    while (held.cap - held.len >= b.len and inFront() and waiting(tty, 0)) {
        const n = sorter.read(&b) orelse break;
        if (n == 0) {
            gone = true;
            break;
        }
        if (sorter.stopped > 0 and sys.key_fd < 0) {
            dropTyped();
            held.add(b[sorter.stopped..n]);
        } else held.add(b[0..n]);
    }
    if (held.len > 0 or gone) wake();
}

fn dropTyped() void {
    const typed = held.items()[held_at..];
    const end = std.mem.indexOf(u8, typed, paste_end);
    const inside = end != null and end.? < std.mem.indexOf(u8, typed, paste_start) orelse typed.len;
    empty();
    if (inside) held.add(paste_end);
}

fn dropOutput() void {
    const TCOFLUSH = 1;
    _ = linux.ioctl(tty, linux.T.CFLSH, TCOFLUSH);
    sys.screen_lost.store(true, .monotonic);
}

fn empty() void {
    held.reset();
    held_at = 0;
    if (gone) return;
    var count: u64 = 0;
    _ = linux.read(filled, std.mem.asBytes(&count), @sizeOf(u64));
}

fn waiting(f: sys.fd_t, ms: i32) bool {
    var p = [1]linux.pollfd{.{ .fd = f, .events = linux.POLL.IN, .revents = 0 }};
    return (sys.check(sys.poll(&p, 1, ms)) catch 0) > 0;
}

pub fn wait(ms: i32) bool {
    return waiting(fd, ms);
}

pub fn read(dst: []u8) usize {
    const h = Hold.on();
    defer h.off();
    if (held.len == 0) take();
    if (held.len == 0 and gone) return 0;
    var kept = part(dst);
    while (look.escHeld()) {
        if (held.len == 0 and waiting(tty, esc_ms)) take();
        const room = dst.len - kept > look.part_max;
        if (held.len > 0 and room) {
            kept += part(dst[kept..]);
            continue;
        }
        kept += look.escFree(dst[kept..]);
        if (held.len == 0) break;
        look.lone_esc = false;
        kept -= 1;
        putBack("\x1b");
    }
    if (kept > 0) return kept;
    dst[0] = 0;
    return 1;
}

const esc_ms = 30;

fn part(dst: []u8) usize {
    const n = @min(dst.len - look.part_max, held.len - held_at);
    @memcpy(dst[0..n], held.items()[held_at..][0..n]);
    held_at += n;
    if (held_at == held.len) empty();
    return if (n > 0) look.take(dst, n) else 0;
}

pub fn suspendDue() void {
    if (sorter.stop_at == 0 or look.graphics_waits > 0 and look.awaited() and sys.nowNs() -| sorter.stop_at < 300 * std.time.ns_per_ms) return;
    sorter.stop_at = 0;
    sorter.send(.TSTP);
}

pub fn putBack(keys: []const u8) void {
    if (keys.len == 0) return;
    const h = Hold.on();
    defer h.off();
    const short = keys.len -| held_at;
    const was = held.len;
    if (held.extend(short).len < short) return held.truncate(was);
    const all = held.items();
    std.mem.copyBackwards(u8, all[held_at + short ..], all[held_at..was]);
    held_at = held_at + short - keys.len;
    @memcpy(all[held_at..][0..keys.len], keys);
    wake();
}

pub const Dropped = struct { any: bool, typed: bool, open: bool, m: u8 };

pub fn drop() Dropped {
    const h = Hold.on();
    defer h.off();
    take();
    const any = held.len > 0;
    var b: [1024]u8 = undefined;
    var typed = false;
    while (held.len > 0) typed = !std.mem.allEqual(u8, b[0..read(&b)], 0) or typed;
    return .{ .any = any, .typed = typed, .open = sorter.open, .m = if (sorter.open) sorter.m else 0 };
}

pub fn lend() void {
    ours = false;
}

pub fn takeBack() void {
    const h = Hold.on();
    defer h.off();
    ours = true;
    take();
}

const Sorter = struct {
    const alone_ns = 100 * std.time.ns_per_ms;
    const again = paste_end ++ "\x03";
    stop_key: u8 = 0,
    suspend_key: u8 = 0,
    drops_output: bool = false,
    signals: bool = false,
    open: bool = false,
    m: u8 = 0,
    leaving: bool = false,
    read_at: u64 = 0,
    stopped: usize = 0,
    stop_at: u64 = 0,

    fn read(self: *Sorter, dst: []u8) ?usize {
        const seen = if (self.open) 0 else self.m;
        const n = sys.read(tty, dst[seen .. dst.len - again.len]) catch if (sys.last_errno == .AGAIN) return null else 0;
        const got = dst[seen..][0..n];
        log(got);
        const before = self.read_at;
        self.read_at = sys.nowNs();
        if (self.open and n == 1 and got[0] == 3 and self.read_at -| before >= alone_ns and !waiting(tty, 30)) {
            self.leaving = !self.leaving;
            return self.keys(dst, if (self.leaving) got else again);
        }
        self.leaving = self.leaving and n == 1 and got[0] == 3;
        if (seen > 0 and std.mem.startsWith(u8, got, paste_start[seen..])) {
            self.m = 0;
            @memcpy(dst[0..seen], paste_start[0..seen]);
            return self.keys(dst, dst[0 .. seen + n]);
        }
        return self.keys(dst, got);
    }

    fn keys(self: *Sorter, dst: []u8, got: []const u8) usize {
        self.stopped = 0;
        for (dst[0..got.len], got, 1..) |*to, c, next| {
            to.* = c;
            if (!self.isSignal(c)) continue;
            to.* = 0;
            self.stopped = next;
        }
        return got.len;
    }

    fn isSignal(self: *Sorter, c: u8) bool {
        const marker = if (self.open) paste_end else paste_start;
        self.m = if (c == marker[self.m]) self.m + 1 else @intFromBool(c == 27);
        if (self.m == marker.len) {
            self.open = !self.open;
            self.m = 0;
        }
        if (self.open or !self.signals or c == 0) return false;
        const signal: linux.SIG = if (c == self.stop_key) .INT else if (c == self.suspend_key) .TSTP else return false;
        if (signal == .TSTP and look.graphics_waits > 0 and look.awaited()) self.stop_at = sys.nowNs() else self.send(signal);
        return true;
    }

    fn send(self: *Sorter, signal: linux.SIG) void {
        if (self.drops_output) dropOutput();
        const before = stops;
        _ = linux.kill(0, signal);
        if (signal == .TSTP and stops != before) suspended = true;
    }
};

test "terminal: a marker cut in pieces is given whole, and what is between the markers is no key" {
    var in = Sorter{};
    var b: [64]u8 = undefined;
    for ([_]struct { []const u8, bool }{
        .{ "a\x1b[20", false }, .{ "0~x\x03", true }, .{ "\x1b[200~\x1b[201", true }, .{ "~", false }, .{ "\x1b[201~", false }, .{ "\x1b\x1b[200~", true },
    }) |c| {
        try std.testing.expectEqual(c[0].len, in.keys(&b, c[0]));
        try std.testing.expectEqualStrings(c[0], b[0..c[0].len]);
        try std.testing.expectEqual(c[1], in.open);
    }
}

test "terminal: keys put back come first, and Ctrl-C drops what was typed before it but never a paste's end" {
    const t = std.testing;
    defer empty();
    var b: [look.part_max + 104]u8 = undefined;
    held.add("cdef");
    try t.expectEqualStrings("cdef", b[0..read(&b)]);
    held.add("ef");
    putBack("abcd");
    putBack("");
    try t.expectEqualStrings("abcdef", b[0..read(&b)]);
    held.add("0123" ++ "x" ** 200);
    try t.expectEqualStrings("0123", b[0..read(&b)][0..4]);
    putBack("zz");
    try t.expectEqualStrings("zzxx", b[0..read(&b)][0..4]);
    for ([_][2][]const u8{ .{ "ls\r", "" }, .{ "a" ++ paste_end ++ "ls\r", paste_end }, .{ paste_start ++ "a" ++ paste_end, "" } }) |c| {
        empty();
        held.add(c[0]);
        dropTyped();
        try t.expectEqualStrings(c[1], held.items());
    }
}

test "terminal: an ESC held at the end of a full read is given with what comes next" {
    const t = std.testing;
    const was = .{ tty, ours, look.cursor_asks, sorter, look.graphics_waits };
    var p: [2]i32 = undefined;
    _ = try sys.check(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer {
        for (p) |f| sys.close(f);
        tty = was[0];
        ours = was[1];
        look.cursor_asks = was[2];
        sorter = was[3];
        look.graphics_waits = was[4];
        look.lone_esc = false;
        empty();
    }
    tty = p[0];
    ours = true;
    sorter = .{};
    log = struct {
        fn f(_: []const u8) void {}
    }.f;
    _ = look.cursorQuestion();
    look.pictureSent();
    var b: [look.part_max + 8]u8 = undefined;
    held.add("\x1b_");
    try t.expectEqualStrings("\x00", b[0..read(&b)]);
    held.add("ccccccc\x1b");
    try sys.writeAll(p[1], "[Cz");
    try t.expectEqualStrings("\x1b_ccccccc", b[0..read(&b)]);
    try t.expectEqualStrings("\x1b[Cz", b[0..read(&b)]);
}
