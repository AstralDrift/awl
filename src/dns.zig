//! Host names for AWL_URL without libc: /etc/hosts first, then one A query over UDP to each
//! nameserver in /etc/resolv.conf (2 s each). IPv4 only, like the rest of http.zig.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

/// The IPv4 address of `name`, or null when nothing answers.
pub fn resolve(name: []const u8) error{NoRandom}!?[4]u8 {
    if (name.len == 0 or name.len > 253) return null;
    var fb: [64 * 1024]u8 = undefined;
    if (sys.readFile("/etc/hosts", &fb)) |hosts| {
        if (fromHosts(hosts, name)) |ip| return ip;
    } else |_| {}
    const conf = sys.readFile("/etc/resolv.conf", &fb) catch return null;
    var it = std.mem.splitScalar(u8, conf, '\n');
    var tried: usize = 0;
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "nameserver")) continue;
        const ns = parseIp(std.mem.trim(u8, line["nameserver".len..], " \t\r")) orelse continue;
        tried += 1;
        if (try query(ns, name)) |ip| return ip;
        if (tried == 3) break;
    }
    return null;
}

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

fn query(ns: [4]u8, name: []const u8) error{NoRandom}!?[4]u8 {
    var pkt: [512]u8 = undefined;
    var id: [2]u8 = undefined;
    try sys.random(&id);
    const q = pkt[0 .. buildQuery(&pkt, id, name) orelse return null];
    const fd = ask(ns, 53, q) catch return null;
    defer sys.close(fd);
    return reply(fd, q, 2000);
}

fn ask(ns: [4]u8, port: u16, q: []const u8) sys.Error!sys.fd_t {
    const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
    errdefer sys.close(fd);
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(ns) };
    _ = try sys.check(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)));
    _ = try sys.check(linux.sendto(fd, q.ptr, q.len, 0, null, 0));
    return fd;
}

fn reply(fd: sys.fd_t, q: []const u8, ms: u64) ?[4]u8 {
    const end = sys.nowNs() + ms * std.time.ns_per_ms;
    var rb: [1024]u8 = undefined;
    while (true) {
        const left = std.math.divCeil(u64, end -| sys.nowNs(), std.time.ns_per_ms) catch unreachable;
        if (left == 0) return null;
        var p = [2]linux.pollfd{ .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }, .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 } };
        const ready = sys.check(sys.poll(&p, 2, @intCast(left))) catch return null;
        if (ready == 0 or p[1].revents != 0) return null;
        const got = sys.check(linux.recvfrom(fd, &rb, rb.len, 0, null, null)) catch |e| {
            if (e == error.Interrupted or sys.last_errno == .AGAIN) continue;
            return null;
        };
        if (answers(rb[0..got], q)) return parseAnswer(rb[0..got], q);
    }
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

test "dns: no query goes out without a random id" {
    const f = struct {
        fn f() bool {
            return if (query(.{ 127, 0, 0, 1 }, "api.example.com")) |_| false else |e| e == error.NoRandom;
        }
    }.f;
    try std.testing.expect(try @import("sandbox.zig").withoutRandom(f));
}

test "dns: replies from elsewhere and to another query are passed over until the right one or the time limit" {
    const t = std.testing;
    const sock = struct {
        fn f(at: *linux.sockaddr.in) !sys.fd_t {
            const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0)));
            at.* = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
            var len: u32 = @sizeOf(linux.sockaddr.in);
            _ = try sys.check(linux.bind(fd, @ptrCast(at), len));
            _ = try sys.check(linux.getsockname(fd, @ptrCast(at), &len));
            return fd;
        }
    }.f;
    var server_at: linux.sockaddr.in = undefined;
    var other_at: linux.sockaddr.in = undefined;
    const server = try sock(&server_at);
    defer sys.close(server);
    const other = try sock(&other_at);
    defer sys.close(other);
    var pkt: [512]u8 = undefined;
    const q = pkt[0..buildQuery(&pkt, .{ 7, 8 }, "api.example.com").?];
    const fd = try ask(.{ 127, 0, 0, 1 }, std.mem.bigToNative(u16, server_at.port), q);
    defer sys.close(fd);
    var got: [512]u8 = undefined;
    var to: linux.sockaddr.in = undefined;
    var to_len: u32 = @sizeOf(linux.sockaddr.in);
    try t.expectEqual(q.len, try sys.check(linux.recvfrom(server, &got, got.len, 0, @ptrCast(&to), &to_len)));
    var r: [256]u8 = undefined;
    @memcpy(r[0..q.len], q);
    r[2..12].* = .{ 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0 };
    r[q.len..][0..16].* = .{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 6, 6, 6 };
    const n = q.len + 16;
    _ = try sys.check(linux.sendto(other, &r, n, 0, @ptrCast(&to), to_len));
    r[1] = 9;
    _ = try sys.check(linux.sendto(server, &r, n, 0, @ptrCast(&to), to_len));
    r[1] = 8;
    r[13] = 'x';
    _ = try sys.check(linux.sendto(server, &r, n, 0, @ptrCast(&to), to_len));
    r[13] = 'a';
    try t.expect(reply(fd, q, 50) == null);
    r[n - 1] = 1;
    _ = try sys.check(linux.sendto(server, &r, n, 0, @ptrCast(&to), to_len));
    try t.expectEqualSlices(u8, &.{ 10, 6, 6, 1 }, &reply(fd, q, 2000).?);
}
