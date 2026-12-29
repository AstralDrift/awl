const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const Ip = std.Io.net.IpAddress;

/// The IPv4 address of `name`, or null when nothing answers.
pub fn resolve(name: []const u8) error{ NoRandom, Cancel }!?[4]u8 {
    if (name.len == 0 or name.len > 253) return null;
    var fb: [64 * 1024]u8 = undefined;
    if (sys.readFile("/etc/hosts", &fb)) |hosts| {
        if (fromHosts(hosts, name)) |ip| return ip;
    } else |_| {}
    const conf = sys.readFile("/etc/resolv.conf", &fb) catch return null;
    var ns: [max_servers]Ip = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, conf, '\n');
    while (it.next()) |line| {
        if (n == ns.len) break;
        if (!std.mem.startsWith(u8, line, "nameserver")) continue;
        ns[n] = .{ .ip4 = .{ .bytes = parseIp(std.mem.trim(u8, line["nameserver".len..], " \t\r")) orelse continue, .port = 53 } };
        n += 1;
    }
    var ip: [4]u8 = undefined;
    return if (try query(ns[0..n], name, 2000, .{ .first = &ip })) ip else null;
}

const max_servers = 3;

pub fn everyAddressIs(name: []const u8, good: *const fn ([16]u8) bool) error{ NoRandom, Cancel }!bool {
    var hosts = Hosts{ .name = name, .good = good };
    if (!(everyLine("/etc/hosts", &hosts) catch |e| (e == error.NotFound))) return false;
    var conf = Conf{ .name = name };
    if (otherNamesFirst(sys.getenv("RES_OPTIONS") orelse "", name)) return false;
    if (!(everyLine("/etc/resolv.conf", &conf) catch false)) return false;
    return query(withAWayThere(conf.ns[0..conf.n]), name, 2000, .{ .every = good });
}

fn everyLine(path: []const u8, reader: anytype) sys.Error!bool {
    const fd = try sys.open(path, .{ .CLOEXEC = true }, 0);
    defer sys.close(fd);
    var b: [longest_line + 1]u8 = undefined;
    var n: usize = 0;
    while (true) {
        n += try sys.fill(fd, b[n..]);
        const at_end = n < b.len;
        const whole = if (at_end) n else (std.mem.lastIndexOfScalar(u8, &b, '\n') orelse return false) + 1;
        if (!allLines(b[0..whole], reader)) return false;
        if (at_end) return true;
        n -= whole;
        std.mem.copyForwards(u8, b[0..n], b[whole..]);
    }
}

const longest_line = 4095;

fn allLines(text: []const u8, reader: anytype) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| if (!reader.line(l)) return false;
    return true;
}

const Hosts = struct {
    name: []const u8,
    good: *const fn ([16]u8) bool,

    fn line(h: *const Hosts, l: []const u8) bool {
        var w = std.mem.tokenizeAny(u8, l[0 .. std.mem.indexOfScalar(u8, l, '#') orelse l.len], &std.ascii.whitespace);
        const ip = w.next() orelse return true;
        while (w.next()) |x| if (std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, x, "."), h.name)) {
            return h.good(std.Io.net.Ip6Address.fromAny(exactIp(ip) orelse return false).bytes);
        };
        return true;
    }
};

fn exactIp(s: []const u8) ?Ip {
    const longest = "0000:0000:0000:0000:0000:0000:0000:0000".len;
    return if (s.len > longest) null else Ip.parse(s, 53) catch null;
}

const Conf = struct {
    name: []const u8,
    ns: [max_servers]Ip = undefined,
    n: usize = 0,

    fn line(c: *Conf, l: []const u8) bool {
        var w = std.mem.tokenizeAny(u8, l, " \t");
        const key = w.next() orelse return true;
        if (std.mem.eql(u8, key, "options") and otherNamesFirst(w.rest(), c.name)) return false;
        if (c.n == c.ns.len or !std.mem.eql(u8, key, "nameserver")) return true;
        if (l[0] != key[0]) return false;
        c.ns[c.n] = nameserver(w.next() orelse return false) orelse return false;
        c.n += 1;
        return true;
    }
};

fn nameserver(s: []const u8) ?Ip {
    const percent = std.mem.indexOfScalar(u8, s, '%') orelse s.len;
    var ip = exactIp(s[0..percent]) orelse return null;
    if (ip == .ip4) return if (percent < s.len) null else ip;
    if (percent < s.len) ip.ip6.interface.index = interfaceIndex(s[percent + 1 ..]) orelse return null;
    return ip;
}

fn interfaceIndex(zone: []const u8) ?u32 {
    var r = std.mem.zeroes(linux.ifreq);
    if (zone.len < r.ifrn.name.len) {
        @memcpy(r.ifrn.name[0..zone.len], zone);
        const any: sys.fd_t = @intCast(sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0)) catch return null);
        defer sys.close(any);
        if (linux.errno(linux.ioctl(any, linux.SIOCGIFINDEX, @intFromPtr(&r))) == .SUCCESS) return @intCast(r.ifru.ivalue);
    }
    return std.fmt.parseInt(u32, zone, 10) catch null;
}

fn withAWayThere(ns: []Ip) []const Ip {
    var n: usize = 0;
    for (ns) |x| {
        if (connected(x)) |fd| sys.close(fd) else |_| if (noWay(sys.last_errno)) continue;
        ns[n] = x;
        n += 1;
    }
    return ns[0..n];
}

fn noWay(e: linux.E) bool {
    return switch (e) {
        .ADDRNOTAVAIL, .NETUNREACH => true,
        else => false,
    };
}

fn otherNamesFirst(options: []const u8, name: []const u8) bool {
    var it = std.mem.splitSequence(u8, options, "ndots:");
    _ = it.first();
    while (it.next()) |x| {
        const digits = x[0 .. std.mem.indexOfAny(u8, x, &std.ascii.whitespace) orelse x.len];
        if ((std.fmt.parseInt(u8, digits, 10) catch return true) > std.mem.count(u8, name, ".")) return true;
    }
    return false;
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

const Wanted = union(enum) { first: *[4]u8, every: *const fn ([16]u8) bool };

fn query(ns: []const Ip, name: []const u8, ms: u64, wanted: Wanted) error{ NoRandom, Cancel }!bool {
    const resend_after = ms / 2;
    const next_server_after = ms;
    var pkts: [2][512]u8 = undefined;
    var questions: [2][]const u8 = undefined;
    for (&pkts, &questions, [_]u8{ type_a, type_aaaa }) |*pkt, *q, asks| {
        var id: [2]u8 = undefined;
        try sys.random(&id);
        const n = buildQuery(pkt, id, name) orelse return false;
        pkt[n - 3] = asks;
        q.* = pkt[0..n];
    }
    const kinds = if (wanted == .every) questions.len else 1;
    const any_reply: sys.fd_t = @intCast(sys.check(linux.epoll_create1(linux.EPOLL.CLOEXEC)) catch return false);
    defer sys.close(any_reply);
    var servers: [max_servers * questions.len]Server = @splat(.{});
    defer for (&servers) |*s| s.drop();
    var asked: usize = 0;
    var next_at: u64 = 0;
    while (true) {
        const now = sys.nowNs() / std.time.ns_per_ms;
        var live = false;
        var wake: u64 = std.math.maxInt(u64);
        for (servers[0..asked], 0..) |*s, i| {
            const q = questions[i % kinds];
            if (s.fd >= 0 and now >= s.end) s.drop();
            if (s.fd >= 0 and now >= s.again) {
                s.again = s.end;
                if (sys.check(linux.sendto(s.fd, q.ptr, q.len, 0, null, 0))) |_| {} else |_| s.drop();
            }
            if (s.fd < 0) {
                if (wanted == .every and s.found == null) return false;
                continue;
            }
            live = true;
            wake = @min(wake, s.again);
        }
        if (asked < ns.len * kinds) {
            if (wanted == .every or !live or now >= next_at) {
                servers[asked] = .{ .fd = ask(ns[asked / kinds], questions[asked % kinds]) catch -1, .again = now + resend_after, .end = now + ms };
                servers[asked].watch(any_reply);
                asked += 1;
                next_at = now + next_server_after;
                continue;
            }
            wake = @min(wake, next_at);
        } else if (!live) {
            if (wanted == .first) return false;
            for (0..ns.len) |i| {
                const programs_without_ipv6_try_another_name = servers[2 * i].found.? == 0;
                if (programs_without_ipv6_try_another_name) return false;
            }
            return ns.len > 0;
        }
        if (!(http.wait(any_reply, @intCast(wake - now)) catch |e| return if (e == error.Cancel) error.Cancel else false)) continue;
        for (servers[0..asked], 0..) |*s, i| if (s.fd >= 0) {
            const q = questions[i % kinds];
            var rb: [1024]u8 = undefined;
            if (sys.check(linux.recvfrom(s.fd, &rb, rb.len, 0, null, null))) |got| {
                if (!answers(rb[0..got], q)) continue;
                switch (wanted) {
                    .first => |ip| {
                        if (parseAnswer(rb[0..got], q)) |a| {
                            ip.* = a;
                            return true;
                        }
                        const failed_for_now = rb[3] & 0x0f == 2;
                        if (failed_for_now and s.again < s.end) {
                            next_at = 0;
                            continue;
                        }
                    },
                    .every => |good| {
                        const maybe_cut = got == rb.len;
                        s.found = if (maybe_cut) return false else countGood(rb[0..got], q, good) orelse return false;
                    },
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
    found: ?usize = null,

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

fn ask(ns: Ip, q: []const u8) sys.Error!sys.fd_t {
    const fd = try connected(ns);
    errdefer sys.close(fd);
    _ = try sys.check(linux.sendto(fd, q.ptr, q.len, 0, null, 0));
    return fd;
}

fn connected(ns: Ip) sys.Error!sys.fd_t {
    const family: u32 = if (ns == .ip4) linux.AF.INET else linux.AF.INET6;
    const fd: sys.fd_t = @intCast(try sys.check(linux.socket(family, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
    errdefer sys.close(fd);
    _ = try sys.check(switch (ns) {
        .ip4 => |a| linux.connect(fd, @ptrCast(&linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, a.port), .addr = @bitCast(a.bytes) }), @sizeOf(linux.sockaddr.in)),
        .ip6 => |a| linux.connect(fd, @ptrCast(&linux.sockaddr.in6{ .port = std.mem.nativeToBig(u16, a.port), .flowinfo = 0, .addr = a.bytes, .scope_id = a.interface.index }), @sizeOf(linux.sockaddr.in6)),
    });
    return fd;
}

const type_a = 1;
const type_cname = 5;
const type_aaaa = 28;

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
            const rec = Record.at(r, i) orelse return null;
            if (rec.class == 1 and sameName(r, i, want)) {
                if (rec.type == type_a and rec.end - rec.data == 4) return r[rec.data..][0..4].*;
                if (rec.type == type_cname and next == null) next = rec.data;
            }
            i = rec.end;
        }
        want = next orelse return null;
    }
    return null;
}

const Record = struct {
    type: u16,
    class: u16,
    data: usize,
    end: usize,

    fn at(r: []const u8, owner: usize) ?Record {
        const i = skipName(r, owner) orelse return null;
        if (i + 10 > r.len) return null;
        const end = i + 10 + std.mem.readInt(u16, r[i + 8 ..][0..2], .big);
        if (end > r.len) return null;
        return .{ .type = std.mem.readInt(u16, r[i..][0..2], .big), .class = std.mem.readInt(u16, r[i + 2 ..][0..2], .big), .data = i + 10, .end = end };
    }
};

fn countGood(r: []const u8, q: []const u8, good: *const fn ([16]u8) bool) ?usize {
    const cut_off = r[2] & 0x02 != 0;
    if (cut_off or r[3] & 0x0f != 0) return null;
    var found: usize = 0;
    var want: usize = 12;
    var i = q.len;
    for (0..std.mem.readInt(u16, r[6..8], .big)) |_| {
        const rec = Record.at(r, i) orelse return null;
        if (rec.class != 1) return null;
        const data = r[rec.data..rec.end];
        switch (rec.type) {
            type_a, type_aaaa => {
                if (rec.type != q[q.len - 3] or !sameName(r, i, want) or data.len != @as(usize, if (rec.type == type_a) 4 else 16)) return null;
                if (!good(if (rec.type == type_a) std.Io.net.Ip6Address.fromIp4(.{ .bytes = data[0..4].*, .port = 0 }).bytes else data[0..16].*)) return null;
                found += 1;
            },
            type_cname => {
                const whole = skipName(r, rec.data) == rec.end and sameName(r, rec.data, rec.data);
                if (!whole or found > 0 or !sameName(r, i, want)) return null;
                want = rec.data;
            },
            else => {},
        }
        i = rec.end;
    }
    return found;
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
            var ip: [4]u8 = undefined;
            return if (query(&.{.{ .ip4 = .loopback(53) }}, "api.example.com", 2000, .{ .first = &ip })) |_| false else |e| e == error.NoRandom;
        }
    }.f;
    try std.testing.expect(try @import("sandbox.zig").withoutRandom(f));
}

test "dns: strangers' replies, a silent server, a slow one that no other answers for, a lost packet, and a server that refuses, says no or cannot look now, for one address and for every address" {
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
            var ip: [4]u8 = undefined;
            return if (try s.asked(ms, .{ .first = &ip }, play)) ip else null;
        }

        fn asked(s: *const Self, ms: u64, wanted: Wanted, comptime play: fn (*const Self) bool) !bool {
            const pid = try sys.check(linux.fork());
            if (pid == 0) linux.exit_group(if (play(s)) 0 else 1);
            const got = query(&.{ .{ .ip4 = .loopback(s.port) }, .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 2 }, .port = s.port } } }, "api.example.com", ms, wanted);
            var status: u32 = 0;
            _ = try sys.check(linux.wait4(@intCast(pid), &status, 0, null));
            try std.testing.expectEqual(@as(u32, 0), status);
            return got;
        }

        fn answer(on: *const Self, i: usize, a: *const Asked, n: u8, records: []const u8) void {
            var r: [1100]u8 = undefined;
            @memcpy(r[0..a.len], a.q[0..a.len]);
            r[2..12].* = .{ 0x81, 0x80, 0, 1, 0, n, 0, 0, 0, 0 };
            @memcpy(r[a.len..][0..records.len], records);
            _ = linux.sendto(on.fds[i], &r, a.len + records.len, 0, @ptrCast(&a.from), @sizeOf(linux.sockaddr.in));
        }

        fn both(on: *const Self, i: usize) struct { a: Asked, aaaa: Asked } {
            const x = on.next(i);
            const y = on.next(i);
            return if (x.q[x.len - 3] == type_a) .{ .a = x, .aaaa = y } else .{ .a = y, .aaaa = x };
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
        var ip: [4]u8 = undefined;
        try t.expect(!try query(&.{.{ .ip4 = .{ .bytes = .{ 255, 255, 255, 255 }, .port = s.port } }}, "api.example.com", long, .{ .first = &ip }));
        try t.expect(!try query(&.{}, "api.example.com", long, .{ .first = &ip }));
        try t.expect(sys.nowNs() - t0 < 100 * std.time.ns_per_s);
    }
    {
        const every = Wanted{ .every = goodInTest };
        const long = 400_000;
        const play = struct {
            fn good(on: *const TestServers, i: usize) void {
                const q = on.both(i);
                on.answer(i, &q.aaaa, 1, good_ipv6);
                on.answer(i, &q.a, 2, good_ipv4 ** 2);
                on.answer(i, &q.a, 1, bad_ipv4);
            }

            fn agree(on: *const TestServers) bool {
                good(on, 0);
                good(on, 1);
                return true;
            }

            fn onlyIpv4AndAStranger(on: *const TestServers) bool {
                for (0..2) |i| {
                    var q = on.both(i);
                    on.answer(i, &q.aaaa, 0, "");
                    q.a.q[1] ^= 1;
                    on.answer(i, &q.a, 1, bad_ipv4);
                    q.a.q[1] ^= 1;
                    on.answer(i, &q.a, 1, good_ipv4);
                }
                return true;
            }

            fn lost(on: *const TestServers) bool {
                good(on, 1);
                const q = on.both(0);
                on.answer(0, &q.a, 1, good_ipv4);
                const again = on.next(0);
                on.answer(0, &again, 1, good_ipv6);
                return std.mem.eql(u8, again.q[0..again.len], q.aaaa.q[0..q.aaaa.len]);
            }

            fn silentSecond(on: *const TestServers) bool {
                good(on, 0);
                return true;
            }

            fn silentAboutIpv6(on: *const TestServers) bool {
                good(on, 1);
                on.answer(0, &on.both(0).a, 1, good_ipv4);
                return true;
            }

            fn disagree(on: *const TestServers) bool {
                good(on, 0);
                on.answer(1, &on.both(1).a, 1, bad_ipv4);
                return true;
            }

            fn badIpv6(on: *const TestServers) bool {
                const q = on.both(0);
                on.answer(0, &q.a, 1, good_ipv4);
                on.answer(0, &q.aaaa, 1, bad_ipv6);
                return true;
            }

            fn cannotNow(on: *const TestServers) bool {
                TestServers.cannotNow(on.fds[0], &on.both(0).aaaa);
                return true;
            }

            fn noAddress(on: *const TestServers) bool {
                good(on, 1);
                const q = on.both(0);
                on.answer(0, &q.a, 0, "");
                on.answer(0, &q.aaaa, 0, "");
                return true;
            }

            fn onlyIpv6(on: *const TestServers) bool {
                good(on, 1);
                const q = on.both(0);
                on.answer(0, &q.a, 0, "");
                on.answer(0, &q.aaaa, 1, good_ipv6);
                return true;
            }

            fn tooLong(on: *const TestServers) bool {
                on.answer(0, &on.both(0).a, 1, good_ipv4 ++ "z" ** 1000);
                return true;
            }

            fn nothing(_: *const TestServers) bool {
                return true;
            }
        };
        inline for (.{ play.agree, play.onlyIpv4AndAStranger, play.lost }) |f| {
            var s = try TestServers.init();
            defer s.deinit();
            try t.expect(try s.asked(2000, every, f));
        }
        inline for (.{ play.silentSecond, play.silentAboutIpv6 }) |f| {
            var s = try TestServers.init();
            defer s.deinit();
            try t.expect(!try s.asked(200, every, f));
        }
        inline for (.{ play.disagree, play.badIpv6, play.cannotNow, play.noAddress, play.onlyIpv6, play.tooLong }) |f| {
            var s = try TestServers.init();
            defer s.deinit();
            try t.expect(!try s.asked(long, every, f));
        }
        var s = try TestServers.init();
        s.deinit();
        try t.expect(!try s.asked(long, every, play.nothing));
        try t.expect(!try query(&.{}, "api.example.com", long, every));
        try t.expect(!try query(&.{.{ .ip4 = .loopback(s.port) }}, "a..example.com", long, every));
    }
}

const ipv4_record = "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04";
const ipv6_record = "\xc0\x0c\x00\x1c\x00\x01\x00\x00\x00\x3c\x00\x10";
const good_ipv4 = ipv4_record ++ "\x01\x01\x01\x01";
const bad_ipv4 = ipv4_record ++ "\x0a\x00\x00\x01";
const good_ipv6 = ipv6_record ++ "\x26\x06" ++ "\x00" ** 13 ++ "\x01";
const bad_ipv6 = ipv6_record ++ "\xfd\x00" ++ "\x00" ** 13 ++ "\x01";

fn goodInTest(ip: [16]u8) bool {
    return ip[0] == 0x26 or std.mem.eql(u8, ip[10..], &.{ 0xff, 0xff, 1, 1, 1, 1 });
}

test "every address: all count, and what is cut off, damaged, refused or out of place makes it uncertain" {
    const t = std.testing;
    const count = struct {
        fn f(asks: u8, flags: [2]u8, n: u8, records: []const u8) ?usize {
            var pkt: [512]u8 = undefined;
            const q = pkt[0..buildQuery(&pkt, .{ 7, 8 }, "api.example.com").?];
            q[q.len - 3] = asks;
            var r: [512]u8 = undefined;
            @memcpy(r[0..q.len], q);
            r[2..12].* = flags ++ [_]u8{ 0, 1, 0, n, 0, 0, 0, 0 };
            @memcpy(r[q.len..][0..records.len], records);
            return countGood(r[0 .. q.len + records.len], q, goodInTest);
        }
    }.f;
    const fine = [2]u8{ 0x81, 0x80 };
    const alias = "\xc0\x0c\x00\x05\x00\x01\x00\x00\x00\x3c\x00\x04\x01x\xc0\x10";
    const alias_ipv4 = "\xc0\x2d" ++ good_ipv4[2..];
    try t.expectEqual(1, count(type_a, fine, 1, good_ipv4));
    try t.expectEqual(3, count(type_a, fine, 3, good_ipv4 ** 3));
    try t.expectEqual(1, count(type_aaaa, fine, 1, good_ipv6));
    try t.expectEqual(0, count(type_a, fine, 0, ""));
    try t.expectEqual(0, count(type_aaaa, fine, 1, alias));
    try t.expectEqual(1, count(type_a, fine, 2, alias ++ alias_ipv4));
    const signature = "\xc0\x0c\x00\x2e\x00\x01\x00\x00\x00\x3c\x00\x02zz";
    try t.expectEqual(1, count(type_a, fine, 2, signature ++ good_ipv4));

    for ([_][]const u8{ good_ipv4 ++ bad_ipv4, bad_ipv4 ++ good_ipv4 }) |x| try t.expectEqual(null, count(type_a, fine, 2, x));
    try t.expectEqual(null, count(type_a, fine, 3, good_ipv4 ** 2 ++ bad_ipv4));
    try t.expectEqual(null, count(type_aaaa, fine, 2, good_ipv6 ++ bad_ipv6));
    try t.expectEqual(null, count(type_a, .{ 0x83, 0x80 }, 1, good_ipv4));
    for ([_]u8{ 0x81, 0x82, 0x83, 0x85 }) |code| try t.expectEqual(null, count(type_a, .{ 0x81, code }, 1, good_ipv4));
    try t.expectEqual(null, count(type_a, fine, 2, good_ipv4));
    for (1..good_ipv4.len) |n| try t.expectEqual(null, count(type_a, fine, 2, (good_ipv4 ** 2)[0 .. good_ipv4.len + n]));
    try t.expectEqual(null, count(type_a, fine, 1, good_ipv6));
    try t.expectEqual(null, count(type_aaaa, fine, 1, good_ipv4));
    try t.expectEqual(null, count(type_a, fine, 2, good_ipv4 ++ "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x03\x01\x01\x01"));
    try t.expectEqual(null, count(type_a, fine, 1, "\xc0\x0c\x00\x01\x00\x03" ++ good_ipv4[6..]));
    try t.expectEqual(null, count(type_a, fine, 1, "\x05other\x00" ++ good_ipv4[2..]));
    try t.expectEqual(null, count(type_a, fine, 2, alias ++ good_ipv4));
    try t.expectEqual(null, count(type_a, fine, 2, "\x05other\x00" ++ alias[2..] ++ "\xc0\x32" ++ good_ipv4[2..]));
    try t.expectEqual(null, count(type_a, fine, 2, alias_ipv4 ++ alias));
    try t.expectEqual(null, count(type_a, fine, 2, good_ipv4 ++ alias));
    try t.expectEqual(null, count(type_a, fine, 1, "\xc0\x0c\x00\x05\x00\x01\x00\x00\x00\x3c\x00\x02\xc0\x2d"));
    try t.expectEqual(null, count(type_a, fine, 1, "\xc0\x0c\x00\x05\x00\x01\x00\x00\x00\x3c\x00\x05\x01x\xc0\x10z"));
}

test "every address: each line of /etc/hosts that names the host counts, IPv4 and IPv6" {
    const t = std.testing;
    const hosts = Hosts{ .name = "a.example.com", .good = goodInTest };
    for ([_][]const u8{
        "",
        "127.0.0.1 localhost\n::1 localhost\nunreadable other.example.com\n",
        "1.1.1.1 a.example.com\n2600::1 A.Example.com\n",
        "1.1.1.1 x # a.example.com\n10.0.0.1 b.a.example.com\n#10.0.0.1 a.example.com\n",
    }) |text| try t.expect(allLines(text, &hosts));
    for ([_][]const u8{
        "10.0.0.1 a.example.com",
        "1.1.1.1 a.example.com\n10.0.0.1 a.example.com\n",
        "1.1.1.1 a.example.com\nfd00::1 x a.example.com\n",
        "::1\ta.example.com.\n",
        "::ffff:10.0.0.1 A.EXAMPLE.COM\r\n",
        "10.0.0.1\x0ba.example.com\n",
        "1.1.1 a.example.com\n",
        "01.1.1.1 a.example.com\n",
        "2600::1%eth0 a.example.com\n",
        "2600::1%" ++ "e" ** 300 ++ " a.example.com\n",
        "a.example.com a.example.com\n",
    }) |text| try t.expect(!allLines(text, &hosts));
}

test "every address: resolv.conf says which nameservers a program asks, and whether for this name first" {
    const t = std.testing;
    const name = "a.example.com";
    var conf = Conf{ .name = name };
    try t.expect(allLines("# nameserver 9.9.9.9\nsearch lan\noptions timeout:1 ndots:2\nnameserver 127.0.0.53 # local\r\nnameserver\t2600::53\nnameserver ::ffff:1.1.1.1\nnameserver unread\n", &conf));
    try t.expectEqual(3, conf.n);
    try t.expect(conf.ns[0].eql(&.{ .ip4 = .{ .bytes = .{ 127, 0, 0, 53 }, .port = 53 } }));
    try t.expect(conf.ns[1].ip6.bytes[0] == 0x26 and conf.ns[1].ip6.interface.isNone());
    try t.expect(conf.ns[2].eql(&.{ .ip6 = .{ .bytes = .{0} ** 10 ++ .{ 0xff, 0xff, 1, 1, 1, 1 }, .port = 53 } }));
    for ([_][]const u8{ "options ndots:3", "options ndots:1 ndots:5\n", " options\tedns0 ndots:3 rotate\n", "options ndots:\n", "options ndots:x\n", "options ndots:300\n", "nameserver 1.1.1\n", "nameserver\n", " nameserver 1.1.1.1\n", "nameserver 1.1.1.1\r\n", "\tnameserver 1.1.1.1\n" }) |text| {
        conf = .{ .name = name };
        try t.expect(!allLines(text, &conf));
    }
    try t.expect(!otherNamesFirst("timeout:1 ndots:1", name));
    for ([_][]const u8{ "ndots:3", "timeout:1 ndots:15" }) |env| try t.expect(otherNamesFirst(env, name));
}

test "every address: the zone of a nameserver is an interface, by its name or its number" {
    const t = std.testing;
    for ([_][]const u8{ "fe80::1%lo", "fe80::1%1" }) |x| try t.expectEqual(1, nameserver(x).?.ip6.interface.index);
    try t.expectEqual(77, nameserver("fe80::1%77").?.ip6.interface.index);
    for ([_][]const u8{ "fe80::1%", "fe80::1%no-such-one", "fe80::1%" ++ "o" ** 300, "fe80::1%4294967296", "1.1.1.1%lo", "%lo" }) |x| try t.expectEqual(null, nameserver(x));
}

test "every address: a nameserver without a way there is left out, one that is refused otherwise is not" {
    const t = std.testing;
    const here = Ip{ .ip4 = .loopback(53) };
    const refused = Ip{ .ip4 = .{ .bytes = .{ 127, 255, 255, 255 }, .port = 53 } };
    for ([_]linux.E{ .ADDRNOTAVAIL, .NETUNREACH }) |e| try t.expect(noWay(e));
    for ([_]linux.E{ .AFNOSUPPORT, .ACCES, .PERM, .INVAL, .MFILE, .CONNREFUSED }) |e| try t.expect(!noWay(e));
    const no_way = nameserver("fe80::1%2147483647").?;
    const rc = linux.socket(linux.AF.INET6, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    const kernel_has_ipv6 = linux.errno(rc) == .SUCCESS;
    if (kernel_has_ipv6) sys.close(@intCast(rc));
    var ns = [_]Ip{ no_way, here, refused };
    try t.expectEqualSlices(Ip, if (kernel_has_ipv6) &.{ here, refused } else &.{ no_way, here, refused }, withAWayThere(&ns));
    ns[0] = no_way;
    try t.expectEqual(@as(usize, if (kernel_has_ipv6) 0 else 1), withAWayThere(ns[0..1]).len);
}

test "every address: the files are read whole, and only a line that is too long is uncertain" {
    const t = std.testing;
    const read = struct {
        fn f(before: usize, last: []const u8, reader: anytype) !bool {
            const fd: sys.fd_t = @intCast(try sys.check(linux.memfd_create("lines", linux.MFD.CLOEXEC)));
            defer sys.close(fd);
            for (0..before) |_| try sys.writeAll(fd, "0.0.0.0 ads.example.net\n");
            try sys.writeAll(fd, last);
            var path: [32]u8 = undefined;
            return everyLine(try std.fmt.bufPrint(&path, "/proc/self/fd/{d}", .{fd}), reader);
        }
    }.f;
    const hosts = Hosts{ .name = "a.example.com", .good = goodInTest };
    for ([_]usize{ 0, 1, 170, 171, 5000 }) |before| {
        try t.expect(try read(before, "1.1.1.1 a.example.com\n0.0.0.0 b.example.com", &hosts));
        try t.expect(!try read(before, "1.1.1.1 a.example.com\n10.0.0.1 a.example.com", &hosts));
        try t.expect(!try read(before, "10.0.0.1 a.example.com\n0.0.0.0 b.example.com\n", &hosts));
    }
    const across = "#" ** 60 ++ "\n10.0.0.1 a.example.com\n" ++ "1.1.1.1 b.example.com\n" ** 3;
    for (0..60) |n| try t.expect(!try read(169, across[n..], &hosts));
    try t.expect(try read(1, "#" ** longest_line ++ "\n", &hosts));
    try t.expect(!try read(1, "#" ** (longest_line + 1) ++ "\n", &hosts));
    var conf = Conf{ .name = "a.example.com" };
    try t.expect(try read(5000, "nameserver 1.1.1.1\n", &conf));
    try t.expectEqual(1, conf.n);
    try t.expect(!try read(5000, "options ndots:5\n", &conf));
    try t.expectError(error.NotFound, everyLine("/no/such/file", &hosts));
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
