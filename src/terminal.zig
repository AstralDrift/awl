const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const look = @import("look.zig");
const contain = @import("contain.zig");
const Buf = @import("buf.zig").Buf;

pub const paste_start = "\x1b[200~";
pub const paste_end = "\x1b[201~";

pub const keys_on = "\x1b[>4;1m\x1b[=5u";
pub const keys_off = "\x1b[=0u\x1b[>4m";

pub var asks = true;

pub fn keysOn() []const u8 {
    return if (async_input and asks) keys_on else "";
}

pub fn enterAlt(out: *const fn ([]const u8) void) void {
    out(keys_off ++ "\x1b[?1049h");
    out(keysOn());
}

pub fn leaveAlt(out: *const fn ([]const u8) void) void {
    out(keys_off ++ "\x1b[?1049l");
    out(keysOn());
}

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

const key_max = 40;
const Key = union(enum) { none, part, key: struct { len: usize, bytes: []const u8 } };

fn keyOf(s: []const u8, b: *[key_max]u8) Key {
    if (s.len < 3 or s[0] != 27 or s[1] != '[' or !std.ascii.isDigit(s[2])) return .none;
    const end = for (s[2..], 2..) |c, i| {
        if (i == key_max) return .none;
        if (!std.ascii.isDigit(c) and c != ';' and c != ':') break i;
    } else {
        if (s.len >= key_max or std.mem.startsWith(u8, paste_start, s) or std.mem.startsWith(u8, paste_end, s)) return .none;
        return .part;
    };
    var p = [3]u21{ 0, 1, 0 };
    var base: u21 = 0;
    var shifted: u21 = 0;
    var fields = std.mem.splitScalar(u8, s[2..end], ';');
    var n: usize = 0;
    while (fields.next()) |field| : (n += 1) {
        if (n == p.len) return .none;
        var of = std.mem.splitScalar(u8, field, ':');
        p[n] = number(of.next().?, p[n]) orelse return .none;
        if (n > 0) continue;
        shifted = number(of.next() orelse "", 0) orelse return .none;
        base = number(of.next() orelse "", 0) orelse return .none;
    }
    const other = s[end] == '~' and n == 3 and p[0] == 27;
    const mods = (p[1] -| 1) & 0x3f;
    if (s[end] == 'u' or other) return .{ .key = .{ .len = end + 1, .bytes = plain(if (other) p[2] else p[0], shifted, base, mods, b) } };
    if (n != 2 or mods != 0 or p[1] == 1 or std.mem.indexOfScalar(u8, "ABCDEFHPQS~", s[end]) == null) return .none;
    const bytes = if (s[end] == '~') std.fmt.bufPrint(b, "\x1b[{d}~", .{p[0]}) else std.fmt.bufPrint(b, "\x1b[{c}", .{s[end]});
    return .{ .key = .{ .len = end + 1, .bytes = bytes catch return .none } };
}

fn number(s: []const u8, none: u21) ?u21 {
    return if (s.len == 0) none else std.fmt.parseInt(u21, s, 10) catch null;
}

fn plain(code: u21, shifted: u21, base: u21, mods: u21, b: *[key_max]u8) []const u8 {
    const shift = mods & 1 != 0;
    const alt = mods & 2 != 0;
    const ctrl = mods & 4 != 0;
    if (mods & ~@as(u21, 7) != 0) return "";
    var c = code;
    switch (code) {
        13, 57414 => if (shift) return "\n" else {
            c = 13;
        },
        9 => if (shift) return "\x1b[Z",
        27, 127 => if (ctrl and code == 127) {
            c = 8;
        },
        57399...57413 => c = "0123456789./*-+"[code - 57399],
        57415 => c = '=',
        57416 => c = ',',
        57417...57426 => return ([_][]const u8{ "\x1b[D", "\x1b[C", "\x1b[A", "\x1b[B", "\x1b[5~", "\x1b[6~", "\x1b[H", "\x1b[F", "\x1b[2~", "\x1b[3~" })[code - 57417],
        57344...57398, 57427...63743 => return "",
        else => if (ctrl) {
            if (c > 126 and base > 0) c = base;
            c = switch (c) {
                'a'...'z' => if (shift) return "" else c & 0x1f,
                'A'...'Z' => if (shift) return "" else c & 0x1f,
                ' ', '@', '2' => 0,
                '[', '3' => 27,
                '\\', '4' => 28,
                ']', '5' => 29,
                '^', '6' => 30,
                '_', '-', '/', '7' => 31,
                '?', '8' => 127,
                else => return "",
            };
        } else if (shift and shifted > 0) {
            c = shifted;
        } else if (shift and c >= 'a' and c <= 'z') {
            c -= 32;
        },
    }
    b[0] = 27;
    const n = std.unicode.utf8Encode(c, b[1..]) catch return "";
    return b[@intFromBool(!alt)..][0 .. n + @intFromBool(alt)];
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
    cut: [key_max]u8 = undefined,
    cut_n: usize = 0,

    fn read(self: *Sorter, dst: []u8) ?usize {
        if (self.cut_n > 0) return self.readOn(dst);
        const seen = if (self.open) 0 else self.m;
        const n = sys.read(tty, dst[seen .. dst.len - again.len]) catch if (sys.last_errno == .AGAIN) return null else 0;
        const got = dst[seen..][0..n];
        log(got);
        const before = self.read_at;
        self.read_at = sys.nowNs();
        const stop = isStop(got);
        if (self.open and stop and self.read_at -| before >= alone_ns and !waiting(tty, 30)) {
            self.leaving = !self.leaving;
            return self.keys(dst, if (self.leaving) "\x03" else again);
        }
        self.leaving = self.leaving and stop;
        if (seen > 0 and std.mem.startsWith(u8, got, paste_start[seen..])) {
            self.m = 0;
            @memcpy(dst[0..seen], paste_start[0..seen]);
            return self.keys(dst, dst[0 .. seen + n]);
        }
        return self.keys(dst, got);
    }

    fn readOn(self: *Sorter, dst: []u8) ?usize {
        const had = self.cut_n;
        const n = sys.read(tty, dst[had .. dst.len - again.len]) catch if (sys.last_errno == .AGAIN) return null else 0;
        if (n == 0) return 0;
        log(dst[had..][0..n]);
        self.read_at = sys.nowNs();
        @memcpy(dst[0..had], self.cut[0..had]);
        self.cut_n = 0;
        return self.keys(dst, dst[0 .. had + n]);
    }

    fn isStop(got: []const u8) bool {
        if (got.len == 1) return got[0] == 3;
        var b: [key_max]u8 = undefined;
        const k = keyOf(got, &b);
        return k == .key and k.key.len == got.len and std.mem.eql(u8, k.key.bytes, "\x03");
    }

    fn keys(self: *Sorter, dst: []u8, got: []const u8) usize {
        self.stopped = 0;
        var b: [key_max]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < got.len) {
            if (!self.open and got[i] == 27) switch (keyOf(got[i..], &b)) {
                .none => {},
                .part => {
                    self.cut_n = got.len - i;
                    @memcpy(self.cut[0..self.cut_n], got[i..]);
                    break;
                },
                .key => |k| {
                    self.m = 0;
                    for (k.bytes) |c| n = self.put(dst, n, c);
                    i += k.len;
                    continue;
                },
            };
            n = self.put(dst, n, got[i]);
            i += 1;
        }
        if (n > 0 or got.len == 0) return n;
        dst[0] = 0;
        return 1;
    }

    fn put(self: *Sorter, dst: []u8, n: usize, c: u8) usize {
        dst[n] = c;
        if (self.isSignal(c)) {
            dst[n] = 0;
            self.stopped = n + 1;
        }
        return n + 1;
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

test "terminal: keys asked for by name come as their own bytes, Shift-Enter as a new line" {
    const t = std.testing;
    var b: [64]u8 = undefined;
    for ([_][2][]const u8{
        .{ "a\x1b[13;2ub", "a\nb" },                       .{ "\x1b[27;2;13~", "\n" },      .{ "\x1b[13;130u", "\n" },    .{ "\x1b[57414;2u", "\n" },
        .{ "\x1b[13;3u", "\x1b\r" },                       .{ "\x1b[13;5u", "\r" },         .{ "\x1b[57414u", "\r" },     .{ "\x1b[27u", "\x1b" },
        .{ "\x1b[99;5u", "\x03" },                         .{ "\x1b[1089::99;5u", "\x03" }, .{ "\x1b[99;133u", "\x03" },  .{ "\x1b[118;6u", "\x00" },
        .{ "\x1b[118:86;6u", "\x00" },                     .{ "\x1b[27;6;86~", "\x00" },    .{ "\x1b[9;2u", "\x1b[Z" },   .{ "\x1b[102;3u", "\x1bf" },
        .{ "\x1b[1092:1060:97;4u", "\x1b\u{424}" },        .{ "\x1b[127;5u", "\x08" },      .{ "\x1b[1;129A", "\x1b[A" }, .{ "\x1b[3;129~", "\x1b[3~" },
        .{ "\x1b[1;5D", "\x1b[1;5D" },                     .{ "\x1b[2;5~", "\x1b[2;5~" },   .{ "\x1b[57417u", "\x1b[D" }, .{ "\x1b[99999999;5u", "\x1b[99999999;5u" },
        .{ "\x1b[200~\x1b[13;2u", "\x1b[200~\x1b[13;2u" },
    }) |c| {
        var in = Sorter{};
        try t.expectEqualStrings(c[1], b[0..in.keys(&b, c[0])]);
    }
    var in = Sorter{};
    try t.expectEqualStrings("a", b[0..in.keys(&b, "a\x1b[13;")]);
    try t.expectEqualStrings("\x1b[13;", in.cut[0..in.cut_n]);
    try t.expectEqual(0, in.keys(&b, ""));
    try t.expectEqualStrings("\x00", b[0..in.keys(&b, "\x1b[13;")]);
    try t.expect(Sorter.isStop("\x1b[99;5u") and Sorter.isStop("\x03") and !Sorter.isStop("\x1b[99;5ux"));
}
