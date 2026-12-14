//! Images for the next user message: pasted from the clipboard (Ctrl-V reads it with wl-paste, or
//! xclip under X11) or attached as @file. Each is held as a base64 data URL until the message is
//! sent, where it becomes an OpenAI-style image_url part beside the text. The text keeps an
//! `[image N]` marker per image; an image whose marker was deleted from the draft is not sent.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const Buf = @import("buf.zig").Buf;

/// Larger images are refused: a 4K screenshot is ~3 MB as PNG; servers cap a request at 20 MB or so.
pub const max_bytes: usize = 10 << 20;
pub const max_images = 8;

/// A data URL's bytes count as this many prompt bytes in awl's estimates (4 bytes ~ 1 token): about
/// 1500 tokens, what vision models charge for a screenshot. The base64 itself is never a token count.
pub const est_bytes: usize = 1500 * 4;

const Pending = struct { mime: []const u8, url: Buf };
var pending: [max_images]Pending = undefined;
var n_pending: usize = 0;

/// The type an image's first bytes say it is; null if it is not one of the four that vision APIs take.
pub fn mimeOf(b: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, b, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, b, "GIF87a") or std.mem.startsWith(u8, b, "GIF89a")) return "image/gif";
    if (b.len >= 12 and std.mem.eql(u8, b[0..4], "RIFF") and std.mem.eql(u8, b[8..12], "WEBP")) return "image/webp";
    return null;
}

pub fn count() usize {
    return n_pending;
}

pub const AddError = error{ NotImage, TooLarge, TooMany };

/// Hold `bytes` for the next message; returns its number (from 1) for the `[image N]` marker.
pub fn add(bytes: []const u8) AddError!usize {
    const mime = mimeOf(bytes) orelse return error.NotImage;
    if (bytes.len > max_bytes) return error.TooLarge;
    if (n_pending == max_images) return error.TooMany;
    const enc = std.base64.standard.Encoder;
    var url = Buf.init(32 + enc.calcSize(bytes.len));
    url.print("data:{s};base64,", .{mime});
    const dst = url.extend(enc.calcSize(bytes.len));
    _ = enc.encode(dst, bytes);
    pending[n_pending] = .{ .mime = mime, .url = url };
    n_pending += 1;
    return n_pending;
}

/// Forget the held images (sent, or the draft was dropped).
pub fn reset() void {
    for (pending[0..n_pending]) |*p| p.url.free();
    n_pending = 0;
}

pub fn marker(n: usize, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "[image {d}]", .{n}) catch "";
}

/// Bytes the image parts of `text`'s message will take: for sizing its buffer.
pub fn partsLen() usize {
    var n: usize = 0;
    for (pending[0..n_pending]) |*p| n += p.url.len + 64;
    return n;
}

/// The held images whose marker is in `text`, as `,{"type":"image_url",…}` parts appended to `out`;
/// then forgets them all. Returns how many were written.
pub fn writeParts(text: []const u8, out: *Buf) usize {
    defer reset();
    var k: usize = 0;
    for (pending[0..n_pending], 1..) |*p, i| {
        var mb: [16]u8 = undefined;
        if (std.mem.indexOf(u8, text, marker(i, &mb)) == null) continue;
        out.add(",{\"type\":\"image_url\",\"image_url\":{\"url\":\"");
        out.add(p.url.items()); // base64 and a data: prefix: nothing to escape
        out.add("\"}}");
        k += 1;
    }
    return k;
}

/// The data URL bytes in one message's JSON (0 for most): what awl's byte-based estimates leave out.
pub fn urlBytes(json: []const u8) struct { bytes: usize, n: usize } {
    if (!std.mem.startsWith(u8, json, "{\"role\":\"user\",\"content\":[")) return .{ .bytes = 0, .n = 0 };
    var r: @TypeOf(urlBytes(json)) = .{ .bytes = 0, .n = 0 };
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, json, i, "\"url\":\"data:")) |at| {
        const s = at + 7;
        const e = std.mem.indexOfScalarPos(u8, json, s, '"') orelse break;
        r.bytes += e - s;
        r.n += 1;
        i = e;
    }
    return r;
}

/// The image on the clipboard, read into `out` (Wayland: wl-paste; X11: xclip). Null when there is
/// none, or no tool to read it with; `why` then says which.
pub fn clipboard(out: *Buf, why: *[]const u8) bool {
    const wayland = sys.getenv("WAYLAND_DISPLAY") != null;
    const tool: []const u8 = if (wayland) "wl-paste" else "xclip";
    var pb: [4096]u8 = undefined;
    const exe = which(tool, &pb) orelse {
        why.* = if (wayland) "no wl-paste to read the clipboard (install wl-clipboard)" else "no xclip to read the clipboard (install xclip)";
        return false;
    };
    var types = Buf.init(64 << 10);
    defer types.free();
    const list_wl = [_:null]?[*:0]const u8{ exe, "--list-types" };
    const list_x = [_:null]?[*:0]const u8{ exe, "-selection", "clipboard", "-t", "TARGETS", "-o" };
    if (!capture(if (wayland) &list_wl else &list_x, &types, 64 << 10)) {
        why.* = "the clipboard could not be read";
        return false;
    }
    const want = [_][:0]const u8{ "image/png", "image/jpeg", "image/webp", "image/gif" };
    const mime: [:0]const u8 = for (want) |w| {
        if (hasLine(types.items(), w)) break w;
    } else {
        why.* = "no image on the clipboard";
        return false;
    };
    const get_wl = [_:null]?[*:0]const u8{ exe, "--no-newline", "--type", mime };
    const get_x = [_:null]?[*:0]const u8{ exe, "-selection", "clipboard", "-t", mime, "-o" };
    if (!capture(if (wayland) &get_wl else &get_x, out, max_bytes + 1)) {
        why.* = "the clipboard image could not be read";
        return false;
    }
    return true;
}

fn hasLine(list: []const u8, want: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, "\r\n");
    while (it.next()) |l| if (std.mem.eql(u8, std.mem.trim(u8, l, " \t"), want)) return true;
    return false;
}

/// `name` found on PATH (an executable file), as a NUL-terminated path in `buf`.
fn which(name: []const u8, buf: *[4096]u8) ?[*:0]const u8 {
    var it = std.mem.tokenizeScalar(u8, sys.getenv("PATH") orelse "/usr/bin:/bin", ':');
    while (it.next()) |dir| {
        const p = std.fmt.bufPrintZ(buf, "{s}/{s}", .{ dir, name }) catch continue;
        if (linux.errno(linux.faccessat(linux.AT.FDCWD, p, linux.X_OK, 0)) == .SUCCESS) return p.ptr;
    }
    return null;
}

/// Run argv (the user's own tool, outside the sandbox: their clipboard) and keep its stdout, at
/// most `cap` bytes; false if it failed or took more than 5 s.
fn capture(argv: [*:null]const ?[*:0]const u8, out: *Buf, cap: usize) bool {
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return false;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.close(p[0]);
        sys.close(p[1]);
        return false;
    }
    if (pid_rc == 0) {
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(p[1], 1);
        _ = linux.dup2(@intCast(devnull), 2);
        sys.unblockAll();
        var env: [1024]?[*:0]const u8 = undefined;
        _ = linux.execve(argv[0].?, argv, sys.childEnvp(sys.envp, &env));
        linux.exit_group(127);
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    sys.close(p[1]);
    defer sys.close(p[0]);
    const deadline = sys.nowNs() + 5 * std.time.ns_per_s;
    var ok = true;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const now = sys.nowNs();
        if (now >= deadline) {
            ok = false;
            break;
        }
        var fds = [1]linux.pollfd{.{ .fd = p[0], .events = linux.POLL.IN, .revents = 0 }};
        const n_ready = sys.check(linux.poll(&fds, 1, @intCast((deadline - now) / std.time.ns_per_ms + 1))) catch |e| {
            if (e == error.Interrupted) continue;
            ok = false;
            break;
        };
        if (n_ready == 0) continue;
        const n = sys.read(p[0], &chunk) catch 0;
        if (n == 0) break;
        if (out.len + n > cap) {
            ok = false;
            break;
        }
        out.add(chunk[0..n]);
    }
    if (!ok) _ = linux.kill(pid, .KILL);
    var status: u32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    return ok and status == 0;
}

const t = std.testing;

test "mimeOf: the four types by their first bytes" {
    try t.expectEqualStrings("image/png", mimeOf("\x89PNG\r\n\x1a\nrest").?);
    try t.expectEqualStrings("image/jpeg", mimeOf("\xff\xd8\xff\xe0").?);
    try t.expectEqualStrings("image/gif", mimeOf("GIF89a..").?);
    try t.expectEqualStrings("image/webp", mimeOf("RIFF\x00\x00\x00\x00WEBPVP8 ").?);
    try t.expect(mimeOf("hello") == null);
}

test "writeParts: images whose marker is in the text, as data URLs; the rest dropped" {
    defer reset();
    try t.expectEqual(@as(usize, 1), try add("\x89PNG\r\n\x1a\nA"));
    try t.expectEqual(@as(usize, 2), try add("GIF89a"));
    try t.expectError(error.NotImage, add("text"));
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 1), writeParts("look at [image 2]", &out));
    try t.expectEqualStrings(",{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/gif;base64,R0lGODlh\"}}", out.items());
    try t.expectEqual(@as(usize, 0), count());
}

test "hasLine: a type listed on its own line" {
    try t.expect(hasLine("text/plain\nimage/png\n", "image/png"));
    try t.expect(!hasLine("image/pngx\n", "image/png"));
}

test "urlBytes: counts data URLs in a user message with parts, nothing elsewhere" {
    const m = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"[image 1]\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,QUJD\"}}]}";
    const r = urlBytes(m);
    try t.expectEqual(@as(usize, 1), r.n);
    try t.expectEqual(@as(usize, "data:image/png;base64,QUJD".len), r.bytes);
    try t.expectEqual(@as(usize, 0), urlBytes("{\"role\":\"user\",\"content\":\"data:x\"}").n);
}
