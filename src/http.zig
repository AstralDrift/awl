//! Minimal HTTP/1.1 client over a raw IPv4 socket: plain HTTP, or HTTPS through tls.zig
//! (std.crypto.tls) with host names resolved by dns.zig. Body is written from caller-owned
//! segments (no request buffer); the response is read through a fixed 16 KB buffer and
//! de-chunked line by line.
const std = @import("std");
const linux = std.os.linux;
const fake = @import("fake.zig");
const sys = @import("sys.zig");
const dns = @import("dns.zig");
const tls = @import("tls.zig");
const Buf = @import("buf.zig").Buf;

pub const Url = struct {
    ip: [4]u8 = .{ 127, 0, 0, 1 },
    port: u16 = 80,
    host: []const u8 = "127.0.0.1", // as typed: name or address, with its port if any
    name: []const u8 = "127.0.0.1", // host without the port (Host header, TLS server name)
    // Path the API's routes hang off (/chat/completions, /models): "/v1" by default. A URL's own path is
    // kept when it ends in /v1 or in Google's /openai (Gemini API) or /openapi (Agent Platform);
    // any other path gets /v1 added ("/run/7" behind a proxy -> "/run/7/v1").
    base: []const u8 = "/v1",
    tls: bool = false,
    named: bool = false, // ip comes from resolve(), not the URL
};

pub const Error = error{ BadUrl, Connect, Http, Closed, Cancel, Lost, Resolve, Tls, NoRandom } || sys.Error;

var base_b: [1024]u8 = undefined; // a base that needs /v1 added (one URL per run)

/// http://host[:port][/path] or https://…; a host name needs resolve() before connect().
pub fn parseUrl(s0: []const u8) Error!Url {
    var s = s0;
    var u = Url{};
    if (std.ascii.startsWithIgnoreCase(s, "http://")) s = s[7..] else if (std.ascii.startsWithIgnoreCase(s, "https://")) {
        s = s[8..];
        u.tls = true;
        u.port = 443;
    } else if (std.mem.indexOf(u8, s, "://") != null) return error.BadUrl;
    if (std.mem.indexOfScalar(u8, s, '/')) |i| {
        const p = std.mem.trimEnd(u8, s[i..], "/");
        if (p.len > 0) u.base = for ([_][]const u8{ "/v1", "/openai", "/openapi" }) |end| {
            if (std.mem.endsWith(u8, p, end)) break p;
        } else (std.fmt.bufPrint(&base_b, "{s}/v1", .{p}) catch return error.BadUrl);
        s = s[0..i];
    }
    u.host = s;
    u.name = s;
    if (std.mem.lastIndexOfScalar(u8, s, ':')) |i| {
        u.port = std.fmt.parseInt(u16, s[i + 1 ..], 10) catch return error.BadUrl;
        u.name = s[0..i];
    }
    if (u.name.len == 0) return error.BadUrl;
    if (std.ascii.eqlIgnoreCase(u.name, "localhost")) return u;
    if (dns.parseIp(u.name)) |ip| {
        u.ip = ip;
        return u;
    }
    for (u.name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '.')) return error.BadUrl;
    u.named = true;
    return u;
}

/// Look up a host name once (/etc/hosts, then the resolv.conf nameservers). Addresses pass through.
pub fn resolve(u: *Url) Error!void {
    if (!u.named) return;
    if (fake.on) if (fake.wire) |*w| return w.lookUp(u);
    u.ip = try dns.resolve(u.name) orelse return error.Resolve;
}

pub fn unresolved(e: Error) []const u8 {
    return if (e == error.NoRandom) sys.no_random else "checked /etc/hosts and the resolv.conf nameservers";
}

/// No byte from the model for this long ends the request (AWL_TIMEOUT; < 0: wait forever). A worker
/// that died without closing TCP, or a NAT that dropped an idle connection, would otherwise hang a
/// run forever: there is no kernel timeout on a read.
pub var idle_ms: i32 = 600_000;
/// Connecting: a dropped SYN would otherwise block ~2 minutes per attempt with Ctrl-C ignored.
pub const connect_ms: i32 = 15_000;
pub var until: u64 = 0;
pub var at_most: u64 = 0;

pub var may_replace_dead = false;
var mute_is_dead_ms: u32 = 30_000;
var look_ms: u32 = probe_every_s * 1000 + 1000;
const probe_after_s = 15;
const probe_every_s = 5;
const max_probes = 127;

pub const Limits = struct {
    idle: i32,
    until: u64,
    whole_from: u64,

    pub fn forCall(left_ms: ?u64) Limits {
        const was = now();
        idle_ms, whole_from = .{ 30_000, 0 };
        const ms: u64 = @min(120_000, @max(left_ms orelse 120_000, 1000));
        until = sys.nowNs() + ms * std.time.ns_per_ms;
        return was;
    }
    pub fn now() Limits {
        return .{ .idle = idle_ms, .until = until, .whole_from = whole_from };
    }
    pub fn restore(was: Limits) void {
        idle_ms = was.idle;
        until = was.until;
        whole_from = was.whole_from;
    }
};

pub fn giveUpAfter(from: u64) void {
    if (idle_ms >= 0) until = from + @as(u64, @intCast(idle_ms)) * std.time.ns_per_ms;
    if (at_most != 0) until = if (until == 0) at_most else @min(until, at_most);
}

pub fn tooLate() bool {
    return until != 0 and sys.nowNs() >= until;
}

pub var whole_from: u64 = 0;

fn idleLeft() i32 {
    if (idle_ms < 0 or whole_from == 0) return idle_ms;
    return @intCast(@as(u64, @intCast(idle_ms)) -| (sys.nowNs() - whole_from) / std.time.ns_per_ms);
}

var take_what_is_there_ms: u32 = 1000;

fn heldPastTheLimit() bool {
    const S = struct {
        var limit: u64 = 0;
        var noticed: u64 = 0;
    };
    if (!tooLate()) return false;
    const t = sys.nowNs();
    if (S.limit != until) S.limit, S.noticed = .{ until, t };
    return t - S.noticed >= @as(u64, take_what_is_there_ms) * std.time.ns_per_ms;
}

fn patience(ms: i32) i32 {
    if (until == 0) return ms;
    const left = std.math.divCeil(u64, until -| sys.nowNs(), std.time.ns_per_ms) catch unreachable;
    return @intCast(@min(left, @as(u64, if (ms < 0) std.math.maxInt(i32) else @intCast(ms))));
}

/// Block until `fd` is readable. SIGINT (via sys.sigfd) turns into error.Cancel.
/// timeout_ms < 0 waits forever; returns false on timeout.
pub fn wait(fd: sys.fd_t, timeout_ms: i32) Error!bool {
    return waitFor(fd, linux.POLL.IN, timeout_ms);
}

pub fn waitFor(fd: sys.fd_t, events: i16, timeout_ms: i32) Error!bool {
    var p = [6]linux.pollfd{
        .{ .fd = fd, .events = events, .revents = 0 },
        .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 }, // < 0: poll skips it
        .{ .fd = if (sys.tick != null and fd != sys.key_fd) sys.key_fd else -1, .events = linux.POLL.IN, .revents = 0 }, // a key: the hook now
        sys.eventPoll(), // copy on select
        .{ .fd = sys.winch_fd, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = sys.late_fd, .events = linux.POLL.IN, .revents = 0 },
    };
    const deadline = sys.nowNs() + @as(u64, @intCast(@max(timeout_ms, 0))) * std.time.ns_per_ms;
    var ev_off = false; // copy on select waits for the keys: this wait returns for them first
    while (true) {
        // rounded up: a wait ends no earlier than asked (a Retry-After of 1 s is not retried at 999 ms)
        const left: i32 = if (timeout_ms < 0) -1 else @intCast(std.math.divCeil(u64, deadline -| sys.nowNs(), std.time.ns_per_ms) catch unreachable);
        // With a tick hook, wake in slices to let the UI redraw and read keys.
        sys.settleDue();
        const slice0: i32 = if (sys.tick != null and (left < 0 or left > sys.tick_ms)) sys.tick_ms else left;
        const slice = sys.settleMs(slice0); // held-back output is due before then
        p[3] = sys.eventPoll();
        if (ev_off) p[3].fd = -1;
        p[5].fd = sys.late_fd;
        const n = sys.check(sys.poll(&p, p.len, slice)) catch |e| {
            if (e == error.Interrupted) continue;
            return e;
        };
        if (n == 0) {
            if (slice == left) return false;
            sys.maybeTick();
            continue;
        }
        if (p[2].revents != 0) sys.keyTick() else sys.maybeTick(); // keys (and focus reports) first
        if (p[3].revents != 0 and !sys.runEvent()) ev_off = true;
        if (p[1].revents != 0) {
            sys.drainSignals();
            return error.Cancel;
        }
        if (p[4].revents != 0) sys.drainResize();
        if (p[5].revents != 0 and sys.late_fd >= 0) sys.on_late();
        if (p[0].revents != 0) return true;
        if (p[2].revents & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0) p[2].fd = -1; // a terminal gone: no busy loop
    }
}

pub fn recv(fd: sys.fd_t, buf: []u8) Error!usize {
    sys.quickAck(fd);
    if (heldPastTheLimit() or (whole_from != 0 and idleLeft() == 0)) return error.Timeout;
    try ready(fd, linux.POLL.IN);
    return sys.read(fd, buf) catch error.Closed;
}

fn ready(fd: sys.fd_t, events: i16) Error!void {
    const total = patience(idleLeft());
    const from = sys.nowNs();
    var second: sys.fd_t = -1;
    defer if (second >= 0) sys.close(second);
    var tries: u32 = 0;
    var worked = false;
    while (true) {
        const gone = (sys.nowNs() - from) / std.time.ns_per_ms;
        const left: u64 = if (total < 0) look_ms else @as(u64, @intCast(total)) -| gone;
        if (try waitFor(fd, events, @intCast(@min(left, look_ms)))) return;
        if (left <= look_ms and total >= 0) return error.Timeout;
        const info = tcpInfo(fd) orelse continue;
        if (info.probes > max_probes - 20) probeForever(fd);
        if (!may_replace_dead or !info.mute()) {
            if (second >= 0) sys.close(second);
            second = -1;
            worked = false;
            continue;
        }
        if (second >= 0) {
            const state = if (tcpInfo(second)) |i| i.state else 0;
            const worked_at_the_last_look = worked;
            worked = worked or state == tcp_established or state == tcp_closed_by_peer;
            if (worked) {
                const first_may_answer_a_probe = !worked_at_the_last_look;
                if (first_may_answer_a_probe) continue;
                may_replace_dead = false;
                resetUnsent(fd);
                return error.Lost;
            }
            tries += 1;
            if (state == tcp_syn_sent and tries * look_ms < connect_ms) continue;
            sys.close(second);
        }
        second = dialPeer(fd);
        tries = 0;
    }
}

const tcp_established = 1;
const tcp_syn_sent = 2;
const tcp_closed_by_peer = 8;

const TcpInfo = extern struct {
    state: u8,
    ca_state: u8,
    retransmits: u8,
    probes: u8,
    backoff_to_rcv_mss: [20]u8,
    unacked: u32,
    sacked_to_fackets: [16]u8,
    last_data_sent: u32,
    last_ack_sent: u32,
    last_data_recv: u32,
    last_ack_recv: u32,

    fn mute(i: TcpInfo) bool {
        return (i.unacked > 0 or i.probes > 0) and @min(i.last_data_recv, i.last_ack_recv) >= mute_is_dead_ms;
    }
};

fn tcpInfo(fd: sys.fd_t) ?TcpInfo {
    var info: TcpInfo = undefined;
    var n: linux.socklen_t = @sizeOf(TcpInfo);
    _ = sys.check(linux.getsockopt(fd, linux.IPPROTO.TCP, linux.TCP.INFO, @ptrCast(&info), &n)) catch return null;
    return if (n == @sizeOf(TcpInfo)) info else null;
}

fn probeForever(fd: sys.fd_t) void {
    setInt(fd, linux.TCP.USER_TIMEOUT, std.math.maxInt(i32));
}

fn setInt(fd: sys.fd_t, option: u32, value: i32) void {
    _ = linux.setsockopt(fd, linux.IPPROTO.TCP, option, std.mem.asBytes(&value), @sizeOf(i32));
}

fn dialPeer(fd: sys.fd_t) sys.fd_t {
    var addr: linux.sockaddr.in = undefined;
    var n: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    _ = sys.check(linux.getpeername(fd, @ptrCast(&addr), &n)) catch return -1;
    const s: sys.fd_t = @intCast(sys.check(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)) catch return -1);
    _ = linux.connect(s, @ptrCast(&addr), n);
    return s;
}

fn resetUnsent(fd: sys.fd_t) void {
    const none = linux.sockaddr.in{ .family = linux.AF.UNSPEC, .port = 0, .addr = 0 };
    _ = linux.connect(fd, @ptrCast(&none), @sizeOf(linux.sockaddr.in));
}

pub fn sendAll(fd: sys.fd_t, data: []const u8) Error!void {
    var b = data;
    while (b.len > 0) {
        if (sys.check(linux.sendto(fd, b.ptr, b.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0))) |n| {
            b = b[n..];
        } else |e| if (e != error.Interrupted) {
            if (sys.last_errno != .AGAIN) return error.Closed;
            try ready(fd, linux.POLL.OUT);
        }
    }
}

/// A connected socket; for https the TLS handshake is done (tls.detail says why when it fails).
pub fn connect(u: Url) Error!sys.fd_t {
    if (fake.on) if (fake.wire) |*w| {
        try w.dial(u);
        return -1;
    };
    const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    errdefer sys.close(fd);
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, u.port), .addr = @bitCast(u.ip) };
    // Non-blocking connect, awaited with poll: bounded by connect_ms and interruptible by Ctrl-C.
    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    const nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
    _ = linux.fcntl(fd, linux.F.SETFL, fl | nonblock);
    const rc = linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
    if (linux.errno(rc) == .INPROGRESS) {
        if (!try waitFor(fd, linux.POLL.OUT, patience(connect_ms))) return error.Connect;
        var err: i32 = 0;
        var len: u32 = @sizeOf(i32);
        _ = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&err), &len);
        if (err != 0) return error.Connect;
    } else _ = sys.check(rc) catch return error.Connect;
    _ = linux.fcntl(fd, linux.F.SETFL, fl);
    setInt(fd, linux.TCP.NODELAY, 1);
    setInt(fd, linux.TCP.KEEPIDLE, probe_after_s);
    setInt(fd, linux.TCP.KEEPINTVL, probe_every_s);
    setInt(fd, linux.TCP.KEEPCNT, max_probes);
    const one: i32 = 1;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.KEEPALIVE, std.mem.asBytes(&one), @sizeOf(i32));
    if (u.tls) try tls.connect(fd, u.name);
    return fd;
}

pub fn flush(u: Url) Error!void {
    if (u.tls and !(fake.on and fake.wire != null)) try tls.flush();
}

pub fn writeOut(fd: sys.fd_t, u: Url, data: []const u8) Error!void {
    if (fake.on) if (fake.wire) |*w| return w.send(data);
    if (u.tls) try tls.writeAll(data) else try sendAll(fd, data);
}

/// A JSON API's request (quota.zig): its extra header lines, each ending in CRLF, and Accept:
/// application/json. Set around one request; "" for every other.
pub var api_head: []const u8 = "";

/// Send a request. `body` segments are written back to back after the header.
/// `keep`: ask the server to keep the connection open for the next request (HTTP/1.1 keep-alive).
pub fn send(fd: sys.fd_t, u: Url, method: []const u8, path: []const u8, key: ?[]const u8, body: []const []const u8, keep: bool) Error!void {
    var total: usize = 0;
    for (body) |b| total += b.len;
    var hb: [1024]u8 = undefined;
    var host_b: [300]u8 = undefined;
    const default_port = u.port == (if (u.tls) @as(u16, 443) else 80);
    const host = if (default_port) u.name else std.fmt.bufPrint(&host_b, "{s}:{d}", .{ u.name, u.port }) catch u.host;
    const accept = if (api_head.len > 0) "application/json" else if (std.mem.eql(u8, method, "GET")) "*/*" else "text/event-stream";
    const head = std.fmt.bufPrint(&hb, "{s} {s}{s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: awl\r\nAccept: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: {s}\r\n", .{ method, u.base, path, host, accept, total, if (keep) "keep-alive" else "close" }) catch return error.Http;
    try writeOut(fd, u, head);
    if (api_head.len > 0) try writeOut(fd, u, api_head);
    if (key) |k| { // written as its own segments: a key of any length (gateway JWTs run to 2 KB)
        try writeOut(fd, u, "Authorization: Bearer ");
        try writeOut(fd, u, k);
        try writeOut(fd, u, "\r\n");
    }
    try writeOut(fd, u, "\r\n");
    for (body) |b| try writeOut(fd, u, b);
    try flush(u);
}

pub const Response = struct {
    fd: sys.fd_t,
    tls: bool = false,
    buf: [16 * 1024]u8 = undefined,
    pos: usize = 0,
    end: usize = 0,
    status: u16 = 0,
    chunked: bool = false,
    left: ?usize = null, // Content-Length remaining, or bytes left in current chunk
    done: bool = false,
    crlf: bool = false, // a chunk's trailing CRLF is still unread
    line: Buf = Buf.init(64 << 20),
    carry: usize = 0,
    html: bool = false, // Content-Type says HTML
    close: bool = false, // the server ends the connection after this response (Connection: close, or HTTP/1.0)
    location_b: [2048]u8 = undefined, // a redirect's Location (fetch)
    location_n: usize = 0,
    // How long the server asks to wait before the next request (Retry-After in seconds, or retry-after-ms,
    // which wins, as in the OpenAI and Anthropic SDKs). A date form is not read: the caller's backoff applies.
    retry_ms: ?u64 = null,
    on_header: ?*const fn (name: []const u8, value: []const u8) void = null,

    fn fill(self: *Response) Error!bool {
        if (self.pos == self.end) {
            self.pos = 0;
            self.end = 0;
        } else if (self.end == self.buf.len) {
            std.mem.copyForwards(u8, &self.buf, self.buf[self.pos..self.end]);
            self.end -= self.pos;
            self.pos = 0;
        }
        const n = if (fake.on and fake.wire != null) try fake.wire.?.read(self.buf[self.end..]) else if (self.tls) try tls.read(self.buf[self.end..]) else try recv(self.fd, self.buf[self.end..]);
        self.end += n;
        return n > 0;
    }

    /// A raw CRLF line from the wire (headers, chunk sizes). Short lines only.
    pub fn rawLine(self: *Response) Error![]const u8 {
        while (true) {
            if (std.mem.indexOfScalar(u8, self.buf[self.pos..self.end], '\n')) |i| {
                const l = self.buf[self.pos .. self.pos + i];
                self.pos += i + 1;
                return std.mem.trimEnd(u8, l, "\r");
            }
            if (self.end - self.pos == self.buf.len) return error.Http;
            if (!try self.fill()) return error.Closed;
        }
    }

    /// A Retry-After style value in `unit` ms (1000 for seconds, 1 for ms): a non-negative decimal number
    /// ("30", "1.5"). Null for anything else (an HTTP date, garbage).
    pub fn waitMs(v: []const u8, unit: u64) ?u64 {
        var ms: u64 = 0;
        var scale = unit; // what one digit is worth now: unit before the point, unit/10, unit/100... after
        var point = false;
        for (v, 0..) |c, i| {
            if (c == '.' and !point and i > 0) {
                point = true;
                continue;
            }
            if (!std.ascii.isDigit(c)) return null;
            if (point) {
                scale /= 10;
                ms += (c - '0') * scale;
            } else ms = @min(ms *| 10 +| (c - '0') * unit, 1 << 40);
        }
        return if (v.len == 0) null else ms;
    }

    pub fn readHead(self: *Response) Error!void {
        if (self.pos == self.end and !try self.fill()) return error.Closed;
        const was = whole_from;
        whole_from = sys.nowNs();
        defer whole_from = was;
        const st = try self.rawLine();
        if (st.len < 12 or !std.mem.startsWith(u8, st, "HTTP/1.")) return error.Http;
        self.status = std.fmt.parseInt(u16, st[9..12], 10) catch return error.Http;
        self.close = st[7] == '0';
        var in_ms = false; // retry-after-ms was read: it wins over Retry-After
        while (true) {
            const h = try self.rawLine();
            if (h.len == 0) break;
            if (tooLate()) return error.Timeout;
            const c = std.mem.indexOfScalar(u8, h, ':') orelse continue;
            const name = h[0..c];
            const val = std.mem.trim(u8, h[c + 1 ..], " \t");
            if (self.on_header) |f| f(name, val);
            if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and std.ascii.indexOfIgnoreCase(val, "chunked") != null) self.chunked = true;
            if (std.ascii.eqlIgnoreCase(name, "content-length")) self.left = std.fmt.parseInt(usize, val, 10) catch null;
            if (std.ascii.eqlIgnoreCase(name, "connection")) self.close = std.ascii.indexOfIgnoreCase(val, "close") != null;
            if (std.ascii.eqlIgnoreCase(name, "content-type")) self.html = std.ascii.indexOfIgnoreCase(val, "html") != null;
            if (std.ascii.eqlIgnoreCase(name, "retry-after-ms")) if (waitMs(val, 1)) |ms| {
                self.retry_ms = ms;
                in_ms = true;
            };
            if (std.ascii.eqlIgnoreCase(name, "retry-after") and !in_ms) self.retry_ms = waitMs(val, 1000) orelse self.retry_ms;
            if (std.ascii.eqlIgnoreCase(name, "location") and val.len <= self.location_b.len) {
                @memcpy(self.location_b[0..val.len], val);
                self.location_n = val.len;
            }
        }
        if (self.chunked) self.left = 0;
    }

    /// Next run of decoded body bytes, or null at end of body.
    pub fn body(self: *Response) Error!?[]const u8 {
        if (self.done) return null;
        if (self.chunked and self.left.? == 0) {
            if (self.crlf) _ = try self.rawLine(); // end of the previous chunk
            self.crlf = true;
            const sz = try self.rawLine();
            const hex = sz[0 .. std.mem.indexOfScalar(u8, sz, ';') orelse sz.len];
            const n = std.fmt.parseInt(usize, std.mem.trim(u8, hex, " "), 16) catch return error.Http;
            if (n == 0) {
                self.done = true;
                const was = whole_from;
                whole_from = sys.nowNs();
                defer whole_from = was;
                // the trailer section ends with an empty line: read it too, so a kept connection starts clean
                while (self.rawLine()) |l| {
                    if (l.len == 0) break;
                    if (tooLate()) {
                        self.close = true;
                        break;
                    }
                } else |_| self.close = true;
                return null;
            }
            self.left = n;
        }
        if (!self.chunked and self.left != null and self.left.? == 0) { // Content-Length: 0 (an empty 401 or 204): nothing to wait for
            self.done = true;
            return null;
        }
        if (self.pos == self.end and !try self.fill()) {
            self.done = true;
            self.close = true; // the server closed the connection: never reused
            if (self.chunked or (self.left != null and self.left.? > 0)) return error.Closed;
            return null;
        }
        var n = self.end - self.pos;
        if (self.left) |l| n = @min(n, l);
        const out = self.buf[self.pos .. self.pos + n];
        self.pos += n;
        if (self.left) |*l| {
            l.* -= n;
            if (!self.chunked and l.* == 0) self.done = true;
        }
        return out;
    }

    /// Next body line without the trailing newline, or null at end.
    /// The returned slice is valid until the next call.
    pub fn nextLine(self: *Response) Error!?[]const u8 {
        self.consume();
        while (true) {
            const have = self.line.items();
            if (std.mem.indexOfScalar(u8, have, '\n')) |i| {
                const l = std.mem.trimEnd(u8, have[0..i], "\r");
                self.carry = i + 1;
                return l;
            }
            const b = try self.body() orelse {
                if (have.len == 0) return null;
                self.carry = have.len;
                return have;
            };
            self.line.add(b);
            if (self.line.full()) return error.Http;
        }
    }
    fn consume(self: *Response) void {
        if (self.carry == 0) return;
        const rest = self.line.items()[self.carry..];
        std.mem.copyForwards(u8, self.line.items()[0..rest.len], rest);
        self.line.truncate(rest.len);
        self.carry = 0;
    }

    /// The connection can carry another request: this response was read to its end and nothing follows it.
    pub fn reusable(self: *const Response) bool {
        return self.done and !self.close and self.pos == self.end and (self.chunked or self.left != null) and (!self.tls or tls.pending() == 0);
    }

    /// Closes the socket unless fd was set to -1 (kept for the next request).
    pub fn deinit(self: *Response) void {
        if (self.fd >= 0) sys.close(self.fd);
        self.line.free();
    }
};

test "parseUrl" {
    const u = try parseUrl("http://127.0.0.1:12434/v1");
    try std.testing.expectEqual(@as(u16, 12434), u.port);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &u.ip);
    try std.testing.expectEqualStrings("127.0.0.1:12434", u.host);
    try std.testing.expectEqualStrings("/v1", u.base);
    try std.testing.expectEqualStrings("/v1", (try parseUrl("http://127.0.0.1:9")).base);
    try std.testing.expectEqualStrings("/run/7/v1", (try parseUrl("http://localhost:9/run/7/v1/")).base);
    try std.testing.expectEqualStrings("/run/7/v1", (try parseUrl("http://localhost:9/run/7")).base);
    try std.testing.expectEqualStrings("/v1beta/openai", (try parseUrl("https://generativelanguage.googleapis.com/v1beta/openai/")).base);
    try std.testing.expectEqualStrings("/v1/projects/p/locations/global/endpoints/openapi", (try parseUrl("https://aiplatform.googleapis.com/v1/projects/p/locations/global/endpoints/openapi")).base);
    const h = try parseUrl("https://openrouter.ai/api/v1");
    try std.testing.expect(h.tls and h.named and h.port == 443);
    try std.testing.expectEqualStrings("openrouter.ai", h.name);
    try std.testing.expectEqualStrings("/api/v1", h.base);
    const hp = try parseUrl("https://localhost:8443");
    try std.testing.expect(hp.tls and !hp.named and hp.port == 8443 and hp.ip[0] == 127);
    try std.testing.expect(!(try parseUrl("http://LocalHost:8080/")).named);
    try std.testing.expectError(error.BadUrl, parseUrl("ftp://x"));
    try std.testing.expectError(error.BadUrl, parseUrl("http://bad_host"));
    try std.testing.expectError(error.BadUrl, parseUrl("http://:80"));
}

/// The status and body lines of `wire` when it arrives as these pieces, one read each.
fn linesOf(pieces: []const []const u8, out: *Buf) !u16 {
    var fds: [2]i32 = undefined;
    // SEQPACKET: each write is one packet and each read returns one, so the split is exact.
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET, 0, &fds)) != .SUCCESS) return error.Connect;
    for (pieces) |p| try sys.writeAll(fds[1], p);
    sys.close(fds[1]);
    var r = Response{ .fd = fds[0] };
    defer r.deinit();
    try r.readHead();
    out.reset();
    while (try r.nextLine()) |l| {
        out.add(l);
        out.byte('\n');
    }
    return r.status;
}

test "a response reads the same wherever the network splits it" {
    const sse = "data: {\"a\":1}\r\n\r\n: comment\n\ndata: [DONE]\n\ntail";
    const want = "data: {\"a\":1}\n\n: comment\n\ndata: [DONE]\n\ntail\n";
    const wires = [_][]const u8{
        // chunks that end mid-line and mid-CRLF, a chunk extension, a one-byte chunk
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "7\r\ndata: {\r\n" ++ "8;x=y\r\n\"a\":1}\r\n\r\n" ++ "1\r\n\n\r\n" ++ "9\r\n: comment\r\n" ++ "12\r\n\n\ndata: [DONE]\n\nta\r\n" ++ "2\r\nil\r\n" ++ "0\r\n\r\n",
        std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{sse.len}) ++ sse,
        "HTTP/1.0 200 OK\r\n\r\n" ++ sse, // no length: the body ends when the server closes
    };
    var got = Buf.init(4096);
    defer got.free();
    for (wires) |wire| {
        try std.testing.expectEqual(@as(u16, 200), try linesOf(&.{wire}, &got));
        try std.testing.expectEqualStrings(want, got.items());
        for (1..wire.len) |k| {
            try std.testing.expectEqual(@as(u16, 200), try linesOf(&.{ wire[0..k], wire[k..] }, &got));
            try std.testing.expectEqualStrings(want, got.items());
        }
    }
}

test "a damaged response is read or refused, and its body is never longer than what was sent" {
    const line = "data: {\"a\":1}\n\n";
    const head = "HTTP/1.1 200 OK\r\n";
    const wires = [_][]const u8{
        head ++ "Transfer-Encoding: chunked\r\n\r\n" ++ ("f\r\n" ++ line ++ "\r\n") ** 20 ++ "0\r\n\r\n",
        head ++ "Content-Length: 300\r\n\r\n" ++ line ** 20,
    };
    var got = Buf.init(4096);
    defer got.free();
    for (wires) |wire| {
        try std.testing.expectEqual(200, try linesOf(&.{wire}, &got));
        try std.testing.expectEqualStrings(line ** 20, got.items());
        var prng = std.Random.DefaultPrng.init(4);
        var read: usize = 0;
        const tries = 200;
        for (0..tries) |_| {
            var b: [512]u8 = undefined;
            const sent = fake.damage(prng.random(), wire, &b);
            got.reset();
            if (linesOf(&.{sent}, &got)) |_| {
                try std.testing.expect(sent.len + "0\r\n\r\n".len > wire.len);
                read += 1;
            } else |e| try std.testing.expect(e == error.Http or e == error.Closed);
            try std.testing.expect(got.len <= sent.len);
        }
        try std.testing.expect(read > 0 and read < tries);
    }
}

test "Retry-After and retry-after-ms: the wait a refused request asks for" {
    const cases = [_]struct { head: []const u8, ms: ?u64 }{
        .{ .head = "Retry-After: 30\r\n", .ms = 30_000 },
        .{ .head = "retry-after: 1.5\r\n", .ms = 1500 },
        .{ .head = "Retry-After: 0\r\n", .ms = 0 },
        .{ .head = "retry-after-ms: 250\r\nRetry-After: 1\r\n", .ms = 250 }, // both: ms wins
        .{ .head = "Retry-After: 1\r\nretry-after-ms: 250\r\n", .ms = 250 },
        .{ .head = "Retry-After: Wed, 21 Oct 2026 07:28:00 GMT\r\n", .ms = null }, // a date: the caller's backoff
        .{ .head = "Retry-After: -5\r\n", .ms = null },
        .{ .head = "Retry-After: .5\r\n", .ms = null },
        .{ .head = "Retry-After: 99999999999999999999999\r\n", .ms = 1 << 40 },
        .{ .head = "", .ms = null },
    };
    for (cases) |c| {
        var buf: [512]u8 = undefined;
        const wire = try std.fmt.bufPrint(&buf, "HTTP/1.1 429 Too Many Requests\r\n{s}Content-Length: 0\r\n\r\n", .{c.head});
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET, 0, &fds)) != .SUCCESS) return error.Connect;
        try sys.writeAll(fds[1], wire);
        sys.close(fds[1]);
        var r = Response{ .fd = fds[0] };
        defer r.deinit();
        try r.readHead();
        try std.testing.expectEqual(@as(u16, 429), r.status);
        try std.testing.expectEqual(c.ms, r.retry_ms);
    }
}

fn dropAllPacketsTo(fd: sys.fd_t) !void {
    const bpf_ret = 6;
    const none = [_]extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 = 0 }{.{ .code = bpf_ret }};
    const prog = extern struct { len: u16, filter: *const anyopaque }{ .len = 1, .filter = &none };
    _ = try sys.check(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.ATTACH_FILTER, @ptrCast(&prog), @sizeOf(@TypeOf(prog))));
}

const no_namespace = 2;

fn becomeAdminOfOwnNetwork() !void {
    _ = try sys.check(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNET));
    const s: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0)));
    defer sys.close(s);
    var lo = std.mem.zeroes(linux.ifreq);
    @memcpy(lo.ifrn.name[0..2], "lo");
    lo.ifru.flags.UP = true;
    _ = try sys.check(linux.ioctl(s, linux.SIOCSIFFLAGS, @intFromPtr(&lo)));
}

test "past the limit what is there is still read, but not for long; a head and what follows the last chunk have the limit as a whole" {
    const was = Limits.now();
    defer was.restore();
    defer take_what_is_there_ms = 1000;
    take_what_is_there_ms = 40;
    var ends: [2]i32 = undefined;
    _ = try sys.check(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &ends));
    defer for (ends) |end| sys.close(end);
    var rest: [32]u8 = undefined;
    until, idle_ms, whole_from = .{ 0, 60_000, sys.nowNs() - 59_900 * std.time.ns_per_ms };
    try std.testing.expectError(error.Timeout, recv(ends[0], &rest));
    try std.testing.expect(sys.nowNs() - whole_from < 90 * std.time.ns_per_s);
    whole_from = 0;

    for ([_]struct { i32, bool }{ .{ 60_000, true }, .{ -1, true }, .{ 0, false } }) |c| {
        idle_ms = c[0];
        for ([_][2][]const u8{ .{ "HTTP/1.1 200 OK\r\nA: ", "b\r\n\r\n" }, .{ "HTTP/1.", "1 200 OK\r\n\r\n" }, .{ "0\r\nA: ", "b\r\n\r\n" } }, 0..) |parts, i| {
            var r = Response{ .fd = ends[0], .chunked = i == 2, .left = 0 };
            defer {
                r.fd = -1;
                r.deinit();
            }
            @memcpy(r.buf[0..parts[0].len], parts[0]);
            r.end = parts[0].len;
            try sys.writeAll(ends[1], parts[1]);
            if (i == 2) {
                try std.testing.expectEqual(null, try r.body());
                try std.testing.expectEqual(c[1], !r.close);
            } else if (c[1]) try r.readHead() else try std.testing.expectError(error.Timeout, r.readHead());
            try std.testing.expectEqual(0, whole_from);
            if (!c[1]) try std.testing.expectEqual(parts[1].len, try recv(ends[0], &rest));
        }
    }

    idle_ms = was.idle;
    try sys.writeAll(ends[1], "x" ** 64);
    var b: [1]u8 = undefined;
    const start = sys.nowNs();
    until = start - 1;
    try std.testing.expectEqual(1, try recv(ends[0], &b));
    while (recv(ends[0], &b)) |_| {
        try std.testing.expect(sys.nowNs() - start < 5 * std.time.ns_per_s);
        try sys.writeAll(ends[1], "x");
    } else |e| try std.testing.expectEqual(error.Timeout, e);
    try std.testing.expect(sys.nowNs() - start >= 40 * std.time.ns_per_ms);
    until += 1;
    try std.testing.expectEqual(1, try recv(ends[0], &b));
    until = 0;
    try std.testing.expectEqual(1, try recv(ends[0], &b));
}

test "a connection that died without a word is given up only when the server takes a new one" {
    const server = struct {
        fn startClosingIdle(l: sys.fd_t, first_after_ms: i32) sys.Error!linux.pid_t {
            const pid = try sys.check(linux.fork());
            if (pid > 0) return @intCast(pid);
            var after_ms = first_after_ms;
            while (true) {
                const new: sys.fd_t = @intCast(sys.check(linux.accept4(l, null, null, linux.SOCK.CLOEXEC)) catch linux.exit_group(1));
                var none: [0]linux.pollfd = .{};
                _ = sys.poll(&none, 0, after_ms);
                after_ms = 0;
                sys.close(new);
            }
        }
    };
    const pid = try sys.check(linux.fork());
    if (pid == 0) {
        becomeAdminOfOwnNetwork() catch linux.exit_group(no_namespace);
        deadConnections(server.startClosingIdle) catch |e| {
            std.debug.print("{s}\n", .{@errorName(e)});
            linux.exit_group(1);
        };
        linux.exit_group(0);
    }
    var st: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid), &st, 0, null)) == .INTR) {}
    if (linux.W.IFEXITED(st) and linux.W.EXITSTATUS(st) == no_namespace) return error.SkipZigTest;
    try std.testing.expectEqual(0, st);
}

fn deadConnections(startClosingIdle: *const fn (sys.fd_t, i32) sys.Error!linux.pid_t) !void {
    const was = .{ Limits.now(), mute_is_dead_ms, look_ms, may_replace_dead };
    defer {
        was[0].restore();
        mute_is_dead_ms = was[1];
        look_ms = was[2];
        may_replace_dead = was[3];
    }
    until = 0;
    idle_ms = 1500;
    mute_is_dead_ms = 200;
    const look_ms_in_tests = 100;
    look_ms = look_ms_in_tests;
    const Case = struct { say: []const u8, dead: bool = true, network_down: bool = false, may_replace_dead: bool = true, closes_idle: bool = false, want: Error };
    for ([_]Case{
        .{ .say = "dead, and the server takes a new one", .want = error.Lost },
        .{ .say = "dead, and the server closes a new one that sends nothing", .closes_idle = true, .want = error.Lost },
        .{ .say = "dead, but this request replaced one before", .may_replace_dead = false, .want = error.Timeout },
        .{ .say = "no new connection opens either", .network_down = true, .want = error.Timeout },
        .{ .say = "the server has the request and thinks", .dead = false, .want = error.Timeout },
    }) |c| {
        const l: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
        defer sys.close(l);
        var addr = linux.sockaddr.in{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        var n: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        _ = try sys.check(linux.bind(l, @ptrCast(&addr), n));
        _ = try sys.check(linux.listen(l, 4));
        _ = try sys.check(linux.getsockname(l, @ptrCast(&addr), &n));
        const fd = try connect(.{ .port = std.mem.bigToNative(u16, addr.port) });
        defer sys.close(fd);
        const server: sys.fd_t = @intCast(try sys.check(linux.accept4(l, null, null, linux.SOCK.CLOEXEC)));
        defer sys.close(server);
        if (c.dead) try dropAllPacketsTo(server);
        if (c.network_down) try dropAllPacketsTo(l);
        may_replace_dead = c.may_replace_dead;
        try sendAll(fd, "request");
        var b: [8]u8 = undefined;
        errdefer std.debug.print("{s}\n", .{c.say});
        const closer = if (c.closes_idle) try startClosingIdle(l, look_ms_in_tests * 3 / 2) else 0;
        defer if (closer > 0) {
            _ = linux.kill(closer, .KILL);
            var st: u32 = 0;
            _ = linux.wait4(closer, &st, 0, null);
        };
        try std.testing.expectError(c.want, recv(fd, &b));
        try std.testing.expectEqual(c.may_replace_dead and c.want != error.Lost, may_replace_dead);
        const still_sends_the_request = tcpInfo(fd).?.state == tcp_established;
        try std.testing.expectEqual(c.want != error.Lost, still_sends_the_request);
    }
}

test "fuzz: parseUrl and waitMs reach their branches and stay safe" {
    var prng = std.Random.DefaultPrng.init(0x12345678);
    const rnd = prng.random();
    const schemes = [_][]const u8{ "http://", "https://", "ftp://", "", "HTTP://", "//" };
    const hosts = [_][]const u8{ "example.com", "a.b.c", "localhost", "127.0.0.1", "10.0.0.1", "-", "x_y", "", "h-h" };
    const tails = [_][]const u8{ "", "/v1", "/openai", "/run/7", "/", ":443", ":0", ":99999", ":8x", ":65535/v1" };
    var buf: [320]u8 = undefined;
    var ok: usize = 0;
    var bad: usize = 0;
    var parsed: usize = 0;
    var rejected: usize = 0;
    var i: usize = 0;
    while (i < 30_000) : (i += 1) {
        var len: usize = 0;
        if (rnd.boolean()) {
            len = rnd.intRangeAtMost(usize, 0, buf.len);
            rnd.bytes(buf[0..len]);
        } else {
            const parts = [_][]const u8{
                schemes[rnd.intRangeLessThan(usize, 0, schemes.len)],
                hosts[rnd.intRangeLessThan(usize, 0, hosts.len)],
                tails[rnd.intRangeLessThan(usize, 0, tails.len)],
            };
            for (parts) |p| {
                const take = @min(p.len, buf.len - len);
                @memcpy(buf[len..][0..take], p[0..take]);
                len += take;
                if (rnd.intRangeAtMost(u8, 0, 7) == 0 and len < buf.len) {
                    buf[len] = rnd.int(u8);
                    len += 1;
                }
            }
        }
        if (parseUrl(buf[0..len])) |u| {
            try std.testing.expect(u.name.len > 0);
            try std.testing.expect(u.base.len > 0);
            ok +%= 1;
        } else |_| {
            bad +%= 1;
        }
        if (Response.waitMs(buf[0..@min(len, 40)], 1000)) |_| {
            parsed +%= 1;
        } else {
            rejected +%= 1;
        }
        if (rnd.intRangeAtMost(u8, 0, 3) == 0) {
            var db: [12]u8 = undefined;
            const dn = rnd.intRangeAtMost(usize, 1, db.len);
            for (db[0..dn]) |*c| c.* = '0' + rnd.intRangeAtMost(u8, 0, 9);
            if (Response.waitMs(db[0..dn], 1000)) |_| {
                parsed +%= 1;
            } else {
                rejected +%= 1;
            }
        }
    }
    std.mem.doNotOptimizeAway(ok);
    std.mem.doNotOptimizeAway(bad);
    try std.testing.expect(i == 30_000);
    try std.testing.expect(ok > 1000);
    try std.testing.expect(bad > 1000);
    try std.testing.expect(parsed > 1000);
    try std.testing.expect(rejected > 100);
}
