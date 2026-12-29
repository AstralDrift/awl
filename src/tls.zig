//! HTTPS for AWL_URL: std.crypto.tls over awl's raw socket, no libc. One connection at a time
//! (awl never has two model requests in flight), so the client and its buffers are globals.
//! Server certificates are checked against the system CA bundle (or AWL_CA_FILE).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const Buf = @import("buf.zig").Buf;
const contain = @import("contain.zig");

const Client = std.crypto.tls.Client;
const Bundle = std.crypto.Certificate.Bundle;

const Error = http.Error;

var fd: i32 = -1;
/// Counts handshakes: the one TLS client belongs to the connection made last, so a kept connection
/// whose epoch is older (fetch or a token request used TLS since) cannot be read or written.
pub var epoch: u32 = 0;
var socket_error: ?Error = null;
var sock_in: std.Io.Reader = undefined;
var sock_out: std.Io.Writer = undefined;
var in_buf: [Client.min_buffer_len]u8 = undefined;
var out_buf: [Client.min_buffer_len]u8 = undefined;
var tls_in: [Client.min_buffer_len]u8 = undefined;
var tls_out: [Client.min_buffer_len]u8 = undefined;
const plain_out = tls_out[0..std.crypto.tls.max_ciphertext_inner_record_len];
var client: Client = undefined;
var bundle: Bundle = .empty;
var bundle_loaded = false;
var bundle_lock: std.Io.RwLock = .init;
var broken = false;
/// The last failure, for the error message.
pub var detail: []const u8 = "";

// The TLS client takes an Io only for its RwLock and for re-reading the OS trust store on Windows; on Linux
// the uncontended lock never calls into it and the rescan path is compiled out (Certificate.Chain is void).
const no_io: std.Io = .{ .userdata = null, .vtable = undefined };

const sock_in_vt: std.Io.Reader.VTable = .{ .stream = streamIn };
const sock_out_vt: std.Io.Writer.VTable = .{ .drain = drainOut };

fn streamIn(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
    _ = r;
    const dest = limit.slice(try w.writableSliceGreedy(1));
    const n = ours(http.recv, .{ fd, dest }) catch |e| {
        socket_error = e;
        return error.ReadFailed;
    };
    if (n == 0) return error.EndOfStream;
    w.advance(n);
    return n;
}

fn drainOut(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    try put(w.buffered());
    var n: usize = w.end;
    for (data[0 .. data.len - 1]) |d| {
        try put(d);
        n += d.len;
    }
    for (0..splat) |_| {
        try put(data[data.len - 1]);
        n += data[data.len - 1].len;
    }
    return w.consume(n);
}

fn put(d: []const u8) std.Io.Writer.Error!void {
    ours(http.sendAll, .{ fd, d }) catch |e| {
        socket_error = e;
        return error.WriteFailed;
    };
}

fn ours(comptime f: anytype, args: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    const mine = epoch;
    defer broken = broken or epoch != mine;
    const result = try contain.outside(f, args);
    return if (epoch == mine) result else error.Closed;
}

fn contained(comptime f: anytype, args: anytype) contain.Panicked!@typeInfo(@TypeOf(f)).@"fn".return_type.? {
    if (broken) return error.Panicked;
    return contain.run(f, args) catch |e| {
        broken = true;
        bundle_lock = .init;
        detail = std.fmt.bufPrint(&detail_b, "awl cannot read what the server sent ({s})", .{contain.said()}) catch unreachable;
        return e;
    };
}

var detail_b: [4200]u8 = undefined;
fn noBundle(out: []u8) []const u8 {
    const named = sys.getenv("AWL_CA_FILE") orelse return "no CA bundle found (set AWL_CA_FILE)";
    return std.fmt.bufPrint(out, "no CA certificate could be read from AWL_CA_FILE={s}", .{named}) catch "no CA certificate could be read from AWL_CA_FILE";
}

test "no CA bundle: the file AWL_CA_FILE names is in the message" {
    const was = sys.envp;
    defer sys.envp = was;
    var b: [100]u8 = undefined;
    sys.envp = &.{"AWL_CA_FILE=/typo.pem"};
    try std.testing.expectEqualStrings("no CA certificate could be read from AWL_CA_FILE=/typo.pem", noBundle(&b));
    sys.envp = &.{};
    try std.testing.expectEqualStrings("no CA bundle found (set AWL_CA_FILE)", noBundle(&b));
}

/// Handshake on the connected socket `s` as a client for `host`. `detail` says why on failure.
pub fn connect(s: i32, host: []const u8) Error!void {
    fd = s;
    epoch +%= 1;
    socket_error = null;
    broken = false;
    loadBundle() catch |e| {
        detail = switch (e) {
            error.NoBundle => noBundle(&detail_b),
            else => "the CA bundle could not be read",
        };
        return error.Tls;
    };
    sock_in = .{ .vtable = &sock_in_vt, .buffer = &in_buf, .seek = 0, .end = 0 };
    sock_out = .{ .vtable = &sock_out_vt, .buffer = &out_buf, .end = 0 };
    var entropy: [Client.Options.entropy_len]u8 = undefined;
    sys.random(&entropy) catch {
        detail = sys.no_random;
        return error.Tls;
    };
    const was = http.whole_from;
    http.whole_from = sys.nowNs();
    defer http.whole_from = was;
    const made = contained(Client.init, .{
        &sock_in, &sock_out,
        Client.Options{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{ .gpa = std.heap.page_allocator, .io = no_io, .lock = &bundle_lock, .bundle = &bundle } },
            .write_buffer = plain_out,
            .read_buffer = &tls_in,
            .entropy = &entropy,
            .realtime_now = .{ .nanoseconds = @as(i96, sys.wallSec()) * std.time.ns_per_s },
            .allow_truncation_attacks = true, // HTTP frames the body itself (Content-Length / chunked)
        },
    }) catch return error.Tls;
    client = made catch |e| {
        if (socket_error) |f| return f;
        if (e == error.TlsConnectionTruncated) return error.Closed;
        detail = @errorName(e);
        return error.Tls;
    };
}

pub const State = struct { client: Client, in: std.Io.Reader, out: std.Io.Writer, bufs: [4][Client.min_buffer_len]u8 };

pub fn save(s: *State) void {
    s.client, s.in, s.out = .{ client, sock_in, sock_out };
    for (&s.bufs, [_][]const u8{ &in_buf, &out_buf, &tls_in, &tls_out }) |*d, b| @memcpy(d, b);
}

pub fn load(s: *const State, socket: i32) void {
    client, sock_in, sock_out = .{ s.client, s.in, s.out };
    for (&s.bufs, [_][]u8{ &in_buf, &out_buf, &tls_in, &tls_out }) |*b, d| @memcpy(d, b);
    fd = socket;
    epoch +%= 1;
    socket_error = null;
    broken = false;
}

pub fn writeAll(data: []const u8) Error!void {
    (contained(std.Io.Writer.writeAll, .{ &client.writer, data }) catch return error.Closed) catch return socket_error orelse error.Closed;
}

/// Encrypt what is buffered and send it: the TLS writer drains into the socket writer's buffer, so both flush.
pub fn flush() Error!void {
    for ([_]*std.Io.Writer{ &client.writer, &sock_out }) |w|
        (contained(std.Io.Writer.flush, .{w}) catch return error.Closed) catch return socket_error orelse error.Closed;
}

/// Decrypted bytes read from the socket and not yet taken.
pub fn pending() usize {
    return if (broken) 0 else client.reader.buffered().len;
}

/// Some decrypted bytes into `dest` (at least one, blocking for the next record); 0 at the end of the stream.
pub fn read(dest: []u8) Error!usize {
    const was = http.whole_from;
    defer http.whole_from = was;
    return (contained(decrypted, .{dest}) catch return error.Closed) catch |e| switch (e) {
        error.EndOfStream => 0,
        error.ReadFailed => socket_error orelse error.Closed,
    };
}

fn decrypted(dest: []u8) std.Io.Reader.Error!usize {
    const r = &client.reader;
    const was = http.whole_from;
    const from = if (was != 0) was else sys.nowNs();
    while (r.buffered().len == 0) {
        const had = sock_in.buffered().len;
        try r.fillMore();
        const part_of_a_record = sock_in.buffered().len > had;
        http.whole_from = if (part_of_a_record) was else from;
    }
    const have = r.buffered();
    const n = @min(have.len, dest.len);
    @memcpy(dest[0..n], have[0..n]);
    r.toss(n);
    return n;
}

test "tls: a connection's state saved and loaded is the same, on the new descriptor and as a handshake of its own" {
    const s = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(s);
    @memcpy(in_buf[0..4], "left");
    sock_in = .{ .vtable = &sock_in_vt, .buffer = &in_buf, .seek = 1, .end = 4 };
    sock_out = .{ .vtable = &sock_out_vt, .buffer = &out_buf, .end = 0 };
    client.reader = .{ .vtable = &sock_in_vt, .buffer = &tls_in, .seek = 2, .end = 7 };
    save(s);
    @memset(&in_buf, 0);
    sock_in.end = 0;
    client.reader.end = 0;
    const before = epoch;
    load(s, 77);
    try std.testing.expectEqualStrings("eft", sock_in.buffered());
    try std.testing.expectEqual(@as(usize, 5), pending());
    try std.testing.expectEqual(@as(i32, 77), fd);
    try std.testing.expectEqual(before +% 1, epoch);
}

fn sentBeforeTheHandshake(comptime certificate: []const u8) [5 + 4 + 38 + 4 + 6 + certificate.len]u8 {
    const hello = "\x02\x00\x00\x26\x03\x03" ++ "R" ** 32 ++ "\x00\xc0\x2f\x00";
    const n = certificate.len;
    const chain = [_]u8{ 0x0b, 0, 0, n + 6, 0, 0, n + 3, 0, 0, n } ++ certificate;
    return [_]u8{ 0x16, 3, 3, 0, hello.len + chain.len } ++ hello.* ++ chain.*;
}

test "a certificate that ends too early fails the handshake; the next one starts afresh, and nothing is read from the failed one" {
    if (!std.debug.runtime_safety) return error.SkipZigTest;
    const saved = .{ bundle, bundle_loaded };
    defer bundle, bundle_loaded = saved;
    bundle, bundle_loaded = .{ .empty, true };
    for ([_][]const u8{
        &sentBeforeTheHandshake(""),
        &sentBeforeTheHandshake("\x30"),
        &sentBeforeTheHandshake("\x30\x84\xff\xff\xff\xff"),
        &sentBeforeTheHandshake("\x30\x10\x30\x0e\xa0\x03\x02\x01\x02"),
    }) |flight| {
        var ends: [2]i32 = undefined;
        _ = try sys.check(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &ends));
        defer for (ends) |end| sys.close(end);
        try sys.writeAll(ends[1], flight);
        try std.testing.expectError(error.Tls, connect(ends[0], "127.0.0.1"));
        try std.testing.expect(std.mem.startsWith(u8, detail, "awl cannot read what the server sent ("));
        try std.testing.expect(broken);
        var b: [8]u8 = undefined;
        try std.testing.expectError(error.Closed, read(&b));
        try std.testing.expectError(error.Closed, writeAll("x"));
        try std.testing.expectError(error.Closed, flush());
        try std.testing.expectEqual(0, pending());
        try std.testing.expect(bundle_lock.tryLock(no_io));
        bundle_lock.unlock(no_io);
    }
}

fn readsPastItsEnd(r: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
    http.whole_from = 1;
    return r.buffer[r.buffer.len + r.end];
}

test "a panic while a record is read ends that connection alone: one loaded after it can be read" {
    if (!std.debug.runtime_safety) return error.SkipZigTest;
    const s = try std.testing.allocator.create(State);
    defer std.testing.allocator.destroy(s);
    broken = false;
    client.reader = .{ .vtable = &sock_in_vt, .buffer = &tls_in, .seek = 0, .end = 4 };
    tls_in[0..4].* = "next".*;
    save(s);
    client.reader = .{ .vtable = &.{ .stream = readsPastItsEnd }, .buffer = &tls_in, .seek = 0, .end = 0 };
    var b: [8]u8 = undefined;
    try std.testing.expectError(error.Closed, read(&b));
    try std.testing.expectEqual(0, http.whole_from);
    client.reader.end = 4;
    try std.testing.expectEqual(0, pending());
    try std.testing.expectError(error.Closed, read(&b));
    load(s, -1);
    try std.testing.expectEqual(4, pending());
    try std.testing.expectEqualStrings("next", b[0..try read(&b)]);
}

test "records without content are not data: the handshake ends after the limit, not with the server" {
    const saved = .{ bundle, bundle_loaded, http.Limits.now() };
    defer {
        bundle, bundle_loaded = .{ saved[0], saved[1] };
        saved[2].restore();
    }
    bundle, bundle_loaded = .{ .empty, true };
    for ([_]struct { i32, Error }{ .{ 0, error.Timeout }, .{ 60_000, error.Closed }, .{ -1, error.Closed } }) |c| {
        http.idle_ms = c[0];
        var ends: [2]i32 = undefined;
        _ = try sys.check(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &ends));
        defer sys.close(ends[0]);
        try sys.writeAll(ends[1], "\x16\x03\x03\x00\x00" ** 9);
        _ = linux.shutdown(ends[1], linux.SHUT.WR);
        defer sys.close(ends[1]);
        try std.testing.expectError(c[1], connect(ends[0], "127.0.0.1"));
        try std.testing.expectEqual(0, http.whole_from);
        broken = false;
    }
}

test "a connection that another one replaced while it waited is over" {
    broken = false;
    const Tick = struct {
        fn alone() Error!usize {
            return 1;
        }
        fn connectsAgain() Error!usize {
            epoch +%= 1;
            return 1;
        }
    };
    try std.testing.expectEqual(1, ours(Tick.alone, .{}));
    try std.testing.expect(!broken);
    try std.testing.expectError(error.Closed, ours(Tick.connectsAgain, .{}));
    try std.testing.expectError(error.Closed, writeAll("x"));
}

const bundle_paths = [_][]const u8{
    "/etc/ssl/certs/ca-certificates.crt", // Debian, Ubuntu, Arch, Alpine
    "/etc/pki/tls/certs/ca-bundle.crt", // Fedora, RHEL
    "/etc/ssl/ca-bundle.pem", // openSUSE
    "/etc/ssl/cert.pem", // macOS-style layouts, some containers
};

/// The CA bundle, once per process: AWL_CA_FILE, else the first well-known path. PEM blocks are decoded
/// into the bundle's byte store and indexed by subject with std's own parser; expired ones are dropped.
fn loadBundle() error{ NoBundle, Decode, OutOfMemory }!void {
    if (bundle_loaded) return;
    const path = sys.getenv("AWL_CA_FILE") orelse for (bundle_paths) |p| {
        if (sys.exists(p)) break p;
    } else return error.NoBundle;
    var pem = Buf.init(8 << 20);
    defer pem.free();
    const f = sys.open(path, .{ .CLOEXEC = true }, 0) catch return error.NoBundle;
    defer sys.close(f);
    while (true) {
        const dst = pem.extend(1 << 16);
        const got = sys.read(f, dst) catch return error.NoBundle;
        pem.truncate(pem.len - (dst.len - got));
        if (got == 0) break;
    }
    const gpa = std.heap.page_allocator;
    const now = sys.wallSec();
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    var text = pem.items();
    while (std.mem.indexOf(u8, text, "-----BEGIN CERTIFICATE-----")) |b| {
        const body_start = b + "-----BEGIN CERTIFICATE-----".len;
        const e = std.mem.indexOfPos(u8, text, body_start, "-----END CERTIFICATE-----") orelse break;
        const b64 = text[body_start..e];
        text = text[e + "-----END CERTIFICATE-----".len ..];
        const start = bundle.bytes.items.len;
        try bundle.bytes.ensureUnusedCapacity(gpa, decoder.calcSizeUpperBound(b64.len));
        const n = decoder.decode(bundle.bytes.unusedCapacitySlice(), b64) catch return error.Decode;
        bundle.bytes.items.len += n;
        (contain.run(Bundle.parseCert, .{ &bundle, gpa, @as(u32, @intCast(start)), now }) catch error.CertificateFieldHasInvalidLength) catch {
            bundle.bytes.items.len = start; // one unparsable certificate does not spoil the bundle
        };
    }
    if (bundle.map.count() == 0) return error.NoBundle;
    bundle_loaded = true;
}

test "tls: the system bundle loads when present" {
    if (!sys.exists(bundle_paths[0]) and sys.getenv("AWL_CA_FILE") == null) return;
    try loadBundle();
    try std.testing.expect(bundle.map.count() > 0);
}

test "tls: a CA file that holds only expired roots, or only certificates that end too early, is no bundle" {
    if (!std.debug.runtime_safety) return error.SkipZigTest;
    const saved = .{ sys.envp, bundle, bundle_loaded };
    defer {
        sys.envp = saved[0];
        bundle = saved[1];
        bundle_loaded = saved[2];
    }
    for ([_][]const u8{
        \\-----BEGIN CERTIFICATE-----
        \\MIIBTjCB9qADAgECAhQLnJ3u0TktVnS13T13sTktn1QdBjAKBggqhkjOPQQDAjAO
        \\MQwwCgYDVQQDDANvbGQwHhcNMjAwMTAxMDAwMDAwWhcNMjAwMTAyMDAwMDAwWjAO
        \\MQwwCgYDVQQDDANvbGQwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATj2R4bqoN3
        \\a+UD6Cr0tbfuyJuoaWHDrAvo/ujus9XREq6Kdw9qXqo4CJyQ+1RcQ/2qarFOOipH
        \\9wD9SyTSAPY5ozIwMDAdBgNVHQ4EFgQUS3uVfn+Fvo+mhFui4u/qXe3e4s8wDwYD
        \\VR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNHADBEAiBAAOUJ7cDyJtBTQwET2ASI
        \\eAFzFApBqsa5vh6YBZTAfgIgE207ZrLlt19rDmWqQUcOJ9nq2Ph/WiIpirAgTxlN
        \\mZY=
        \\-----END CERTIFICATE-----
        ,
        "-----BEGIN CERTIFICATE-----\nMA==\n-----END CERTIFICATE-----\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n",
        "-----BEGIN CERTIFICATE-----\nMBAwDqADAgEC\n-----END CERTIFICATE-----\n",
    }) |pem| {
        bundle = .empty;
        bundle_loaded = false;
        var pb: [64]u8 = undefined;
        const p = try std.fmt.bufPrint(&pb, "/tmp/awl-ca-{d}.pem", .{linux.getpid()});
        const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        var zb: [80]u8 = undefined;
        defer _ = linux.unlink(sys.z(&zb, p));
        try sys.writeAll(f, pem);
        sys.close(f);
        var eb: [96]u8 = undefined;
        const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "AWL_CA_FILE={s}", .{p})};
        sys.envp = &e;
        try std.testing.expectError(error.NoBundle, loadBundle());
    }
}

test "a full write buffer goes out in one flush: the client's flush encrypts what fits in one empty socket buffer and drops the rest" {
    const header_iv_mac_and_type = std.crypto.tls.record_header_len + 8 + 16 + 1;
    try std.testing.expect(plain_out.len <= std.crypto.tls.max_ciphertext_inner_record_len);
    try std.testing.expect(plain_out.len + header_iv_mac_and_type <= out_buf.len);
}
