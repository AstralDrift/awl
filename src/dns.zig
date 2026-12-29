//! Host names for AWL_URL without libc: /etc/hosts first, then one A query over UDP to each
//! nameserver in /etc/resolv.conf (2 s each). IPv4 only, like the rest of http.zig.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");

/// The IPv4 address of `name`, or null when nothing answers.
pub fn resolve(name: []const u8) error{ NoRandom, Cancel }!?[4]u8 {
    if (name.len == 0 or name.len > 253) return null;
    var fb: [64 * 1024]u8 = undefined;
    if (sys.readFile("/etc/hosts", &fb)) |hosts| {
        if (fromHosts(hosts, name)) |ip| return ip;
    } else |_| {}
    const conf = sys.readFile("/etc/resolv.conf", &fb) catch return null;
    var ns: [max_servers][4]u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, conf, '\n');
    while (it.next()) |line| {
        if (n == ns.len) break;
        if (!std.mem.startsWith(u8, line, "nameserver")) continue;
        ns[n] = parseIp(std.mem.trim(u8, line["nameserver".len..], " \t\r")) orelse continue;
        n += 1;
    }
    return query(ns[0..n], 53, name, 2000);
}

const max_servers = 3;

/// "a.b.c.d" as bytes, else null.
pub fn parseIp(s: []const u8) ?[4]u8 {
    var ip: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    for (&ip) |*b| b.* = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    if (it.next() != null) return null;
    return ip;
}

fn fromHosts(text: []const u8, name: []const u8) ?[4]u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l0| {
        const l = l0[0 .. std.mem.indexOfScalar(u8, l0, '#') orelse l0.len];
        var w = std.mem.tokenizeAny(u8, l, " \t\r");
        const ip = parseIp(w.next() orelse continue) orelse continue;
        while (w.next()) |h| if (std.ascii.eqlIgnoreCase(h, name)) return ip;
    }
    return null;
}

fn query(ns: []const [4]u8, port: u16, name: []const u8, ms: u64) error{ NoRandom, Cancel }!?[4]u8 {
    const resend_after = ms / 2;
    const next_server_after = ms;
    var pkt: [512]u8 = undefined;
    var id: [2]u8 = undefined;
    try sys.random(&id);
    const q = pkt[0 .. buildQuery(&pkt, id, name) orelse return null];
    const any_reply: sys.fd_t = @intCast(sys.check(linux.epoll_create1(linux.EPOLL.CLOEXEC)) catch return null);
    defer sys.close(any_reply);
    var servers: [max_servers]Server = @splat(.{});
    defer for (&servers) |*s| s.drop();
    var asked: usize = 0;
    var next_at: u64 = 0;
    while (true) {
        const now = sys.nowNs() / std.time.ns_per_ms;
        var live = false;
        var wake: u64 = std.math.maxInt(u64);
        for (servers[0..asked]) |*s| {
            if (s.fd >= 0 and now >= s.end) s.drop();
            if (s.fd >= 0 and now >= s.again) {
                s.again = s.end;
                if (sys.check(linux.sendto(s.fd, q.ptr, q.len, 0, null, 0))) |_| {} else |_| s.drop();
            }
            if (s.fd < 0) continue;
            live = true;
            wake = @min(wake, s.again);
        }
        if (asked < ns.len) {
            if (!live or now >= next_at) {
                servers[asked] = .{ .fd = ask(ns[asked], port, q) catch -1, .again = now + resend_after, .end = now + ms };
                servers[asked].watch(any_reply);
                asked += 1;
                next_at = now + next_server_after;
                continue;
            }
            wake = @min(wake, next_at);
        } else if (!live) return null;
        if (!(http.wait(any_reply, @intCast(wake - now)) catch |e| return if (e == error.Cancel) error.Cancel else null)) continue;
        for (servers[0..asked]) |*s| if (s.fd >= 0) {
            var rb: [1024]u8 = undefined;
            if (sys.check(linux.recvfrom(s.fd, &rb, rb.len, 0, null, null))) |got| {
                if (!answers(rb[0..got], q)) continue;
                if (parseAnswer(rb[0..got], q)) |ip| return ip;
                const failed_for_now = rb[3] & 0x0f == 2;
                if (failed_for_now and s.again < s.end) {
                    next_at = 0;
                    continue;
                }
            } else |e| if (e == error.Interrupted or sys.last_errno == .AGAIN) continue;
            s.drop();
        };
    }
}

const Server = struct {
    fd: sys.fd_t = -1,
    again: u64 = 0,
    end: u64 = 0,

    fn watch(s: *Server, ep: sys.fd_t) void {
        if (s.fd < 0) return;
        var ev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .fd = s.fd } };
        _ = sys.check(linux.epoll_ctl(ep, linux.EPOLL.CTL_ADD, s.fd, &ev)) catch s.drop();
    }

    fn drop(s: *Server) void {
        if (s.fd >= 0) sys.close(s.fd);
        s.fd = -1;
    }
};

fn ask(ns: [4]u8, port: u16, q: []const u8) sys.Error!sys.fd_t {
    const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
    errdefer sys.close(fd);
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(ns) };
    _ = try sys.check(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)));
    _ = try sys.check(linux.sendto(fd, q.ptr, q.len, 0, null, 0));
    return fd;
}

/// A standard recursive A query for `name`; its length in `pkt`, or null for a bad name.
pub fn buildQuery(pkt: *[512]u8, id: [2]u8, name: []const u8) ?usize {
    pkt[0..12].* = .{ id[0], id[1], 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0 };
    var n: usize = 12;
    var labels = std.mem.splitScalar(u8, std.mem.trimEnd(u8, name, "."), '.');
    while (labels.next()) |l| {
        if (l.len == 0 or l.len > 63 or n + 1 + l.len + 5 > pkt.len) return null;
        pkt[n] = @intCast(l.len);
        @memcpy(pkt[n + 1 .. n + 1 + l.len], l);
        n += 1 + l.len;
    }
    pkt[n..][0..5].* = .{ 0, 0, 1, 0, 1 }; // root label, type A, class IN
    return n + 5;
}

fn answers(r: []const u8, q: []const u8) bool {
    return r.len >= q.len and r[0] == q[0] and r[1] == q[1] and r[2] & 0xf8 == 0x80 and
        std.mem.eql(u8, r[4..6], q[4..6]) and std.ascii.eqlIgnoreCase(r[12..q.len], q[12..]);
}

pub fn parseAnswer(r: []const u8, q: []const u8) ?[4]u8 {
    if (!answers(r, q) or (r[3] & 0x0f) != 0) return null;
    var want: usize = 12;
    for (0..9) |_| {
        var next: ?usize = null;
        var i = q.len;
        for (0..std.mem.readInt(u16, r[6..8], .big)) |_| {
            const owner = i;
            i = skipName(r, i) orelse return null;
            if (i + 10 > r.len) return null;
            const typ = std.mem.readInt(u16, r[i..][0..2], .big);
            const class = std.mem.readInt(u16, r[i + 2 ..][0..2], .big);
            const len = std.mem.readInt(u16, r[i + 8 ..][0..2], .big);
            i += 10;
            if (i + len > r.len) return null;
            if (class == 1 and sameName(r, owner, want)) {
                if (typ == 1 and len == 4) return r[i..][0..4].*;
                if (typ == 5 and next == null) next = i;
            }
            i += len;
        }
        want = next orelse return null;
    }
    return null;
}

fn sameName(r: []const u8, a0: usize, b0: usize) bool {
    var a = a0;
    var b = b0;
    for (0..128) |_| {
        const x = label(r, &a) orelse return false;
        const y = label(r, &b) orelse return false;
        if (!std.ascii.eqlIgnoreCase(x, y)) return false;
        if (x.len == 0) return true;
    }
    return false;
}

fn label(r: []const u8, at: *usize) ?[]const u8 {
    while (at.* < r.len) {
        const i = at.*;
        const c = r[i];
        if (c < 64) {
            if (i + 1 + c > r.len) return null;
            at.* = i + 1 + c;
            return r[i + 1 ..][0..c];
        }
        if (c < 0xc0 or i + 2 > r.len) return null;
        at.* = std.mem.readInt(u16, r[i..][0..2], .big) & 0x3fff;
        if (at.* >= i) return null;
    }
    return null;
}

/// Past a (possibly compressed) name starting at `i`.
fn skipName(r: []const u8, start: usize) ?usize {
    var i = start;
    while (i < r.len) {
        const c = r[i];
        if (c == 0) return i + 1;
        if (c & 0xc0 == 0xc0) return if (i + 2 <= r.len) i + 2 else null;
        i += 1 + c;
    }
    return null;
}

test "dns: query layout and answer parsing with a compressed name and a CNAME first" {
    var pkt: [512]u8 = undefined;
    const n = buildQuery(&pkt, .{ 0xab, 0xcd }, "api.example.com").?;
    try std.testing.expectEqual(@as(usize, 12 + 1 + 3 + 1 + 7 + 1 + 3 + 1 + 4), n);
    try std.testing.expectEqualSlices(u8, &.{ 0xab, 0xcd, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 3, 'a', 'p', 'i' }, pkt[0..16]);
    // reply: same question, then CNAME (compressed name, 5-byte rdata) and an A record
    var r: [128]u8 = undefined;
    @memcpy(r[0..n], pkt[0..n]);
    r[2] = 0x81;
    r[3] = 0x80;
    r[7] = 2;
    var i = n;
    r[i..][0..12].* = .{ 0xc0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, 5 }; // CNAME: name ptr, type 5, class, ttl, rdlen 5
    i += 12;
    r[i..][0..5].* = .{ 1, 'x', 0xc0, 16, 0 };
    i += 5;
    r[i..][0..14].* = .{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 1 };
    i += 14;
    r[i..][0..2].* = .{ 2, 3 };
    i += 2;
    try std.testing.expectEqualSlices(u8, &.{ 10, 1, 2, 3 }, &parseAnswer(r[0..i], pkt[0..n]).?);
    pkt[1] = 0xce;
    try std.testing.expect(parseAnswer(r[0..i], pkt[0..n]) == null); // wrong id
    pkt[1] = 0xcd;
    r[3] = 0x83; // NXDOMAIN
    try std.testing.expect(parseAnswer(r[0..i], pkt[0..n]) == null);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &fromHosts("# c\n127.0.0.1 localhost Awl-Host # x\n::1 ip6\n", "awl-host").?);
    try std.testing.expect(fromHosts("127.0.0.1 localhost\n", "other") == null);
    try std.testing.expect(parseIp("1.2.3") == null and parseIp("1.2.3.4").?[3] == 4);
}

test "dns: a reply to another question, for another name or with a name that loops is refused" {
    const t = std.testing;
    var pkt: [512]u8 = undefined;
    const q = pkt[0..buildQuery(&pkt, .{ 7, 8 }, "api.example.com").?];
    var r: [256]u8 = undefined;
    const reply_to = struct {
        fn f(out: *[256]u8, question: []const u8, n: u8, rest: []const u8) []u8 {
            @memcpy(out[0..question.len], question);
            out[2..12].* = .{ 0x81, 0x80, 0, 1, 0, n, 0, 0, 0, 0 };
            @memcpy(out[question.len..][0..rest.len], rest);
            return out[0 .. question.len + rest.len];
        }
    }.f;
    const a = [_]u8{ 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 0, 0, 1 };
    const good = reply_to(&r, q, 1, "\xc0\x0c" ++ a);
    try t.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, &parseAnswer(good, q).?);
    r[13] = 'A';
    try t.expect(parseAnswer(good, q) != null);
    r[2] = 0x01;
    try t.expect(parseAnswer(good, q) == null);
    r[2] = 0x81;
    for (0..good.len) |n| try t.expect(parseAnswer(good[0..n], q) == null);
    var other: [512]u8 = undefined;
    const q2 = other[0..buildQuery(&other, .{ 7, 8 }, "api.example.net").?];
    try t.expect(parseAnswer(reply_to(&r, q2, 1, "\xc0\x0c" ++ a), q) == null);
    try t.expect(parseAnswer(reply_to(&r, q, 1, "\x04evil\x00" ++ a), q) == null);
    try t.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, &parseAnswer(reply_to(&r, q, 2, "\xc0\x0c" ++ "\x00\x05\x00\x01\x00\x00\x00\x3c\x00\x04\x01x\xc0\x10" ++ "\x01x\x07example\x03com\x00" ++ a), q).?);
    try t.expect(parseAnswer(reply_to(&r, q, 1, "\xc0\x0c" ++ "\x00\x05\x00\x01\x00\x00\x00\x3c\x00\x02\xc0\x0c"), q) == null);
    const at: u8 = @intCast(q.len);
    try t.expect(parseAnswer(reply_to(&r, q, 1, &[_]u8{ 0xc0, at } ++ a), q) == null);
    try t.expect(parseAnswer(reply_to(&r, q, 1, &[_]u8{ 3, 'a', 'p', 'i', 0xc0, at } ++ a), q) == null);
}

test "dns: a damaged reply gives an address it holds or none" {
    const t = std.testing;
    var pkt: [512]u8 = undefined;
    const q = pkt[0..buildQuery(&pkt, .{ 7, 8 }, "api.example.com").?];
    const good = "\x07\x08\x81\x80\x00\x01\x00\x02\x00\x00\x00\x00\x03api\x07example\x03com\x00\x00\x01\x00\x01" ++
        "\xc0\x0c\x00\x05\x00\x01\x00\x00\x00\x3c\x00\x04\x01x\xc0\x10" ++ "\xc0\x2d\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\x0a\x00\x00\x01";
    try t.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, &parseAnswer(good, q).?);
    var prng = std.Random.DefaultPrng.init(3);
    var b: [good.len]u8 = undefined;
    var read: usize = 0;
    const tries = 5000;
    for (0..tries) |_| {
        const r = @import("fake.zig").damage(prng.random(), good, &b);
        const ip = parseAnswer(r, q) orelse continue;
        try t.expect(std.mem.indexOf(u8, r, &ip) != null);
        read += 1;
    }
    try t.expect(read > 0 and read < tries / 2);
}

test "dns: no query goes out without a random id" {
    const f = struct {
        fn f() bool {
            return if (query(&.{.{ 127, 0, 0, 1 }}, 53, "api.example.com", 2000)) |_| false else |e| e == error.NoRandom;
        }
    }.f;
    try std.testing.expect(try @import("sandbox.zig").withoutRandom(f));
}

test "dns: strangers' replies, a silent server, a slow one that no other answers for, a lost packet, and a server that refuses, says no or cannot look now" {
    const t = std.testing;
    const TestServers = struct {
        const Self = @This();
        fds: [2]sys.fd_t,
        port: u16,

        const Asked = struct { q: [512]u8 = undefined, len: usize = 0, from: linux.sockaddr.in = undefined };

        fn bound(ip: [4]u8, port: u16) !sys.fd_t {
            const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0)));
            errdefer sys.close(fd);
            const patience = linux.timeval{ .sec = 20, .usec = 0 };
            _ = try sys.check(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, @ptrCast(&patience), @sizeOf(linux.timeval)));
            var at = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(ip) };
            _ = try sys.check(linux.bind(fd, @ptrCast(&at), @sizeOf(linux.sockaddr.in)));
            return fd;
        }

        fn init() !Self {
            for (0..50) |_| {
                const a = try bound(.{ 127, 0, 0, 1 }, 0);
                errdefer sys.close(a);
                var at: linux.sockaddr.in = undefined;
                var len: u32 = @sizeOf(linux.sockaddr.in);
                _ = try sys.check(linux.getsockname(a, @ptrCast(&at), &len));
                const port = std.mem.bigToNative(u16, at.port);
                const b = bound(.{ 127, 0, 0, 2 }, port) catch {
                    sys.close(a);
                    continue;
                };
                return .{ .fds = .{ a, b }, .port = port };
            }
            return error.NoPort;
        }

        fn close(s: *Self, i: usize) void {
            if (s.fds[i] >= 0) sys.close(s.fds[i]);
            s.fds[i] = -1;
        }

        fn deinit(s: *Self) void {
            for (0..s.fds.len) |i| s.close(i);
        }

        fn next(s: *const Self, i: usize) Asked {
            var a: Asked = .{};
            var len: u32 = @sizeOf(linux.sockaddr.in);
            a.len = sys.check(linux.recvfrom(s.fds[i], &a.q, a.q.len, 0, @ptrCast(&a.from), &len)) catch linux.exit_group(3);
            return a;
        }

        fn say(fd: sys.fd_t, a: *const Asked, ip: ?[4]u8) void {
            var r: [600]u8 = undefined;
            @memcpy(r[0..a.len], a.q[0..a.len]);
            r[2..12].* = .{ 0x81, if (ip == null) 0x83 else 0x80, 0, 1, 0, @intFromBool(ip != null), 0, 0, 0, 0 };
            r[a.len..][0..12].* = .{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4 };
            r[a.len + 12 ..][0..4].* = ip orelse @splat(0);
            _ = linux.sendto(fd, &r, a.len + @as(usize, if (ip == null) 0 else 16), 0, @ptrCast(&a.from), @sizeOf(linux.sockaddr.in));
        }

        fn cannotNow(fd: sys.fd_t, a: *const Asked) void {
            var r: [512]u8 = a.q;
            r[2..4].* = .{ 0x81, 0x82 };
            _ = linux.sendto(fd, &r, a.len, 0, @ptrCast(&a.from), @sizeOf(linux.sockaddr.in));
        }

        fn run(s: *const Self, ms: u64, comptime play: fn (*const Self) bool) !?[4]u8 {
            const pid = try sys.check(linux.fork());
            if (pid == 0) linux.exit_group(if (play(s)) 0 else 1);
            const ip = query(&.{ .{ 127, 0, 0, 1 }, .{ 127, 0, 0, 2 } }, s.port, "api.example.com", ms);
            var status: u32 = 0;
            _ = try sys.check(linux.wait4(@intCast(pid), &status, 0, null));
            try std.testing.expectEqual(@as(u32, 0), status);
            return ip;
        }
    };
    {
        var s = try TestServers.init();
        defer s.deinit();
        const wrong = struct {
            fn f(on: *const TestServers) bool {
                var a = on.next(0);
                const bad = [4]u8{ 10, 6, 6, 6 };
                const other = TestServers.bound(.{ 127, 0, 0, 1 }, 0) catch return false;
                TestServers.say(other, &a, bad);
                a.q[1] ^= 1;
                TestServers.say(on.fds[0], &a, bad);
                a.q[1] ^= 1;
                a.q[13] = 'x';
                TestServers.say(on.fds[0], &a, bad);
                a.q[13] = 'a';
                return true;
            }

            fn thenRight(on: *const TestServers) bool {
                if (!f(on)) return false;
                const a = on.next(0);
                TestServers.say(on.fds[0], &a, .{ 10, 6, 6, 1 });
                return true;
            }
        };
        try t.expect(try s.run(200, wrong.f) == null);
        s.deinit();
        s = try TestServers.init();
        try t.expectEqualSlices(u8, &.{ 10, 6, 6, 1 }, &(try s.run(2000, wrong.thenRight)).?);
    }
    {
        var s = try TestServers.init();
        defer s.deinit();
        const play = struct {
            fn silent(on: *const TestServers) bool {
                _ = on.next(0);
                const b = on.next(1);
                TestServers.say(on.fds[1], &b, .{ 10, 0, 0, 2 });
                return true;
            }

            fn slow(on: *const TestServers) bool {
                const a = on.next(0);
                var other = [1]linux.pollfd{.{ .fd = on.fds[1], .events = linux.POLL.IN, .revents = 0 }};
                const other_asked = (sys.check(sys.poll(&other, 1, 800)) catch return false) > 0;
                if (other_asked) TestServers.say(on.fds[1], &on.next(1), .{ 10, 0, 0, 2 });
                TestServers.say(on.fds[0], &a, .{ 10, 0, 0, 1 });
                return !other_asked;
            }
        };
        try t.expectEqualSlices(u8, &.{ 10, 0, 0, 2 }, &(try s.run(2000, play.silent)).?);
        s.deinit();
        s = try TestServers.init();
        try t.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, &(try s.run(2000, play.slow)).?);
    }
    {
        var s = try TestServers.init();
        defer s.deinit();
        s.close(1);
        const play = struct {
            fn f(on: *const TestServers) bool {
                const a = on.next(0);
                const again = on.next(0);
                TestServers.say(on.fds[0], &a, .{ 10, 0, 0, 1 });
                return std.mem.eql(u8, a.q[0..a.len], again.q[0..again.len]);
            }
        }.f;
        try t.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, &(try s.run(2000, play)).?);
    }
    {
        var s = try TestServers.init();
        defer s.deinit();
        const play = struct {
            fn once(on: *const TestServers) bool {
                TestServers.cannotNow(on.fds[0], &on.next(0));
                TestServers.say(on.fds[0], &on.next(0), .{ 10, 0, 0, 1 });
                return true;
            }

            fn twice(on: *const TestServers) bool {
                for (0..2) |_| TestServers.cannotNow(on.fds[0], &on.next(0));
                return true;
            }

            fn otherAskedAtOnce(on: *const TestServers) bool {
                TestServers.cannotNow(on.fds[0], &on.next(0));
                TestServers.say(on.fds[1], &on.next(1), .{ 10, 0, 0, 2 });
                return true;
            }
        };
        try t.expectEqualSlices(u8, &.{ 10, 0, 0, 2 }, &(try s.run(400_000, play.otherAskedAtOnce)).?);
        s.close(1);
        try t.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, &(try s.run(2000, play.once)).?);
        try t.expect(try s.run(2000, play.twice) == null);
    }
    {
        const long = 400_000;
        var s = try TestServers.init();
        defer s.deinit();
        const play = struct {
            fn no(on: *const TestServers) bool {
                const a = on.next(0);
                TestServers.say(on.fds[0], &a, null);
                return second(on);
            }

            fn second(on: *const TestServers) bool {
                const b = on.next(1);
                TestServers.say(on.fds[1], &b, .{ 10, 0, 0, 2 });
                return true;
            }

            fn none(_: *const TestServers) bool {
                return true;
            }
        };
        try t.expectEqualSlices(u8, &.{ 10, 0, 0, 2 }, &(try s.run(long, play.no)).?);
        s.close(0);
        try t.expectEqualSlices(u8, &.{ 10, 0, 0, 2 }, &(try s.run(long, play.second)).?);
        s.close(1);
        const t0 = sys.nowNs();
        try t.expect(try s.run(long, play.none) == null);
        try t.expect(try query(&.{.{ 255, 255, 255, 255 }}, s.port, "api.example.com", long) == null);
        try t.expect(try query(&.{}, s.port, "api.example.com", long) == null);
        try t.expect(sys.nowNs() - t0 < 100 * std.time.ns_per_s);
    }
}

test "fuzz: parseAnswer reaches records and stays safe on hostile replies" {
    var prng = std.Random.DefaultPrng.init(0xD15EA5E);
    const rnd = prng.random();
    var pkt: [512]u8 = undefined;
    const qn = buildQuery(&pkt, .{ 0x12, 0x34 }, "api.example.com").?;
    var buf: [600]u8 = undefined;
    var taken: usize = 0;
    var refused: usize = 0;
    var i: usize = 0;
    while (i < 30_000) : (i += 1) {
        switch (rnd.intRangeAtMost(u8, 0, 3)) {
            0 => {
                const len = rnd.intRangeAtMost(usize, 0, buf.len);
                rnd.bytes(buf[0..len]);
                if (parseAnswer(buf[0..len], pkt[0..qn])) |_| {
                    taken +%= 1;
                } else {
                    refused +%= 1;
                }
            },
            1 => {
                @memcpy(buf[0..qn], pkt[0..qn]);
                buf[2] = 0x81;
                buf[3] = 0x80;
                std.mem.writeInt(u16, buf[6..8], 1, .big);
                buf[qn] = 0xc0;
                buf[qn + 1] = 0x0c;
                std.mem.writeInt(u16, buf[qn + 2 ..][0..2], 1, .big);
                std.mem.writeInt(u16, buf[qn + 4 ..][0..2], 1, .big);
                std.mem.writeInt(u32, buf[qn + 6 ..][0..4], 0, .big);
                std.mem.writeInt(u16, buf[qn + 10 ..][0..2], 4, .big);
                buf[qn + 12 ..][0..4].* = .{ 1, 2, 3, 4 };
                const ip = parseAnswer(buf[0 .. qn + 16], pkt[0..qn]) orelse return error.TestExpectedAddress;
                try std.testing.expectEqual([4]u8{ 1, 2, 3, 4 }, ip);
                taken +%= 1;
            },
            2 => {
                @memcpy(buf[0..qn], pkt[0..qn]);
                buf[2] = 0x81;
                buf[3] = 0x80;
                std.mem.writeInt(u16, buf[6..8], rnd.intRangeAtMost(u16, 1, 8), .big);
                buf[qn] = 0xc0;
                buf[qn + 1] = 0x0c;
                if (parseAnswer(buf[0 .. qn + 2], pkt[0..qn])) |_| {
                    taken +%= 1;
                } else {
                    refused +%= 1;
                }
            },
            else => {
                @memcpy(buf[0..qn], pkt[0..qn]);
                buf[2] = 0x81;
                buf[3] = 0x80;
                const ancount = rnd.intRangeAtMost(u16, 1, 6);
                std.mem.writeInt(u16, buf[6..8], ancount, .big);
                var w: usize = qn;
                var rec: usize = 0;
                while (rec < ancount and w + 14 <= buf.len) : (rec += 1) {
                    switch (rnd.intRangeAtMost(u8, 0, 4)) {
                        0 => {
                            buf[w] = 0xc0;
                            buf[w + 1] = 0x0c;
                            w += 2;
                        },
                        1 => {
                            std.mem.writeInt(u16, buf[w..][0..2], 0xc000 | @as(u16, @intCast(w)), .big);
                            w += 2;
                        },
                        2 => {
                            std.mem.writeInt(u16, buf[w..][0..2], 0xc000 | rnd.int(u16), .big);
                            w += 2;
                        },
                        3 => {
                            const room = @min(@as(usize, rnd.intRangeAtMost(u8, 1, 12)), buf.len - w - 1);
                            buf[w] = @intCast(room);
                            rnd.bytes(buf[w + 1 ..][0..room]);
                            w += 1 + room;
                            buf[w] = 0;
                            w += 1;
                        },
                        else => {
                            buf[w] = 0;
                            w += 1;
                        },
                    }
                    if (w + 10 > buf.len) break;
                    const typ: u16 = switch (rnd.intRangeAtMost(u8, 0, 2)) {
                        0 => 1,
                        1 => 5,
                        else => rnd.int(u16),
                    };
                    std.mem.writeInt(u16, buf[w..][0..2], typ, .big);
                    std.mem.writeInt(u16, buf[w + 2 ..][0..2], if (rnd.boolean()) @as(u16, 1) else rnd.int(u16), .big);
                    std.mem.writeInt(u32, buf[w + 4 ..][0..4], rnd.int(u32), .big);
                    const rdlen: u16 = switch (rnd.intRangeAtMost(u8, 0, 3)) {
                        0 => 4,
                        1 => rnd.intRangeAtMost(u16, 0, 3),
                        2 => rnd.intRangeAtMost(u16, 5, 16),
                        else => rnd.intRangeAtMost(u16, 200, 900),
                    };
                    std.mem.writeInt(u16, buf[w + 8 ..][0..2], rdlen, .big);
                    w += 10;
                    const put = @min(@as(usize, rdlen), buf.len - w);
                    rnd.bytes(buf[w..][0..put]);
                    w += put;
                }
                const total = switch (rnd.intRangeAtMost(u8, 0, 2)) {
                    0 => w,
                    1 => rnd.intRangeAtMost(usize, qn, w),
                    else => @min(w, qn + rnd.intRangeAtMost(usize, 0, 24)),
                };
                if (parseAnswer(buf[0..total], pkt[0..qn])) |_| {
                    taken +%= 1;
                } else {
                    refused +%= 1;
                }
            },
        }
    }
    std.mem.doNotOptimizeAway(taken);
    std.mem.doNotOptimizeAway(refused);
    try std.testing.expect(i == 30_000);
    try std.testing.expect(taken > 1000);
    try std.testing.expect(refused > 1000);
}
