//! Images for the next user message: pasted from the clipboard (Ctrl-V reads it with wl-paste, or
//! xclip under X11) or attached as @file. Each is held as a base64 data URL until the message is
//! sent, where it becomes an OpenAI-style image_url part beside the text. The text keeps an
//! `[image N]` marker per image; an image whose marker was deleted from the draft is not sent.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const sandbox = @import("sandbox.zig");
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

pub fn writeParts(text: []const u8, out: *Buf) usize {
    defer if (!waiting) reset();
    var k: usize = 0;
    for (pending[0..n_pending], 1..) |*p, i| {
        var mb: [16]u8 = undefined;
        if (std.mem.indexOf(u8, text, marker(i, &mb)) == null) continue;
        out.add(part_open);
        out.add(p.url.items()); // base64 and a data: prefix: nothing to escape
        out.add("\"}}");
        k += 1;
    }
    return k;
}

pub var waiting = false;

pub fn named(text: []const u8) bool {
    for (0..n_pending) |i| {
        var mb: [16]u8 = undefined;
        if (std.mem.indexOf(u8, text, marker(i + 1, &mb)) != null) return true;
    }
    return false;
}

const part_open = ",{\"type\":\"image_url\",\"image_url\":{\"url\":\"";

/// AWL_VISION=0, or the server refused an image: `read` then attaches none.
pub var vision = true;
/// The server's model list says the model takes images. Else a server without vision may drop them
/// without an error (one llama.cpp-based server answered 200), so read's result hedges: `unsure`.
pub var listed = false;
pub const unsure = " (if you see no image, the server dropped it: say so)";
pub const no_vision = "this model cannot see images here (its server says so, or AWL_VISION=0)";

/// Images the model's `read` calls opened in this step, as image_url parts. They go to the model in
/// one user message after the step's tool results: OpenAI-compatible servers (OpenAI's own) take
/// image parts in user messages only, not in tool results.
var seen = Buf.init(max_images * (max_bytes / 3 * 4 + 256));
var seen_names = Buf.init(max_images * 4200);
var n_seen: usize = 0;
pub const seen_prefix = "[Images from read: ";
/// How the message that carries only read's images starts.
pub const seen_json = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" ++ seen_prefix;

/// The most image data (base64) one request carries: servers cap a request at about 20 MB.
pub const max_request_bytes: usize = 20 << 20;

/// Hold image `bytes` (`name`: its file, a PDF page) for the user message after this step's results.
/// TooMuch: the step's images would pass max_request_bytes, and the request could carry none of them.
pub fn attach(bytes: []const u8, name: []const u8) (AddError || error{TooMuch})!void {
    const mime = mimeOf(bytes) orelse return error.NotImage;
    if (bytes.len > max_bytes) return error.TooLarge;
    if (n_seen == max_images) return error.TooMany;
    const enc = std.base64.standard.Encoder;
    if (seen.len + enc.calcSize(bytes.len) > max_request_bytes) return error.TooMuch;
    seen.add(part_open);
    seen.print("data:{s};base64,", .{mime});
    _ = enc.encode(seen.extend(enc.calcSize(bytes.len)), bytes);
    seen.add("\"}}");
    if (n_seen > 0) seen_names.add(", ");
    seen_names.add(name);
    n_seen += 1;
}

const Held = struct { bytes: usize, names: usize, n: usize };

pub fn held() Held {
    return .{ .bytes = seen.len, .names = seen_names.len, .n = n_seen };
}

pub fn keepOnly(h: Held) void {
    seen.truncate(h.bytes);
    seen_names.truncate(h.names);
    n_seen = h.n;
}

pub fn seenCount() usize {
    return n_seen;
}

/// The user message that carries the held images (JSON, into `out`); then forgets them.
pub fn takeSeen(out: *Buf) void {
    out.add("{\"role\":\"user\",\"content\":[");
    writeSeen(out);
    out.add("]}");
}

/// The held images as content parts (a text part naming them first), into `out`; then forgets them.
pub fn writeSeen(out: *Buf) void {
    defer dropSeen();
    out.add("{\"type\":\"text\",\"text\":");
    var txt = Buf.init(seen_names.len + 64);
    defer txt.free();
    seenText(&txt);
    @import("buf.zig").str(out, txt.items());
    out.byte('}');
    out.add(seen.items());
}

/// The text of that message: which files the images are.
pub fn seenText(out: *Buf) void {
    out.add(seen_prefix);
    out.add(seen_names.items());
    out.byte(']');
}

pub fn seenLen() usize {
    return seen.len + seen_names.len * 6 + 128;
}

pub fn dropSeen() void {
    seen.reset();
    seen_names.reset();
    n_seen = 0;
}

/// `seen_msg` (a message with only read's images) and the user message `next` after it as one
/// message, into `out`: next's text or parts first, then the images. False (nothing written) when
/// seen_msg is not such a message or next is not a user message as awl writes them.
pub fn merge(seen_msg: []const u8, next: []const u8, out: *Buf) bool {
    const head = "{\"role\":\"user\",\"content\":";
    if (!std.mem.startsWith(u8, seen_msg, seen_json) or !std.mem.endsWith(u8, seen_msg, "]}")) return false;
    if (!std.mem.startsWith(u8, next, head) or !std.mem.endsWith(u8, next, "}")) return false;
    const v = next[head.len .. next.len - 1];
    if (v.len < 2) return false;
    const text = v[0] == '"' and v[v.len - 1] == '"';
    if (!text and !(v[0] == '[' and v[v.len - 1] == ']')) return false;
    out.add(head);
    if (text) {
        out.add("[{\"type\":\"text\",\"text\":");
        out.add(v);
        out.byte('}');
    } else out.add(v[0 .. v.len - 1]);
    out.byte(',');
    out.add(seen_msg[head.len + 1 ..]); // its parts, then "]}"
    return true;
}

/// The images part of a message merge() made, as a message of its own, into `out` (nothing for any
/// other message).
pub fn unmerge(m: []const u8, out: *Buf) void {
    const head = "{\"role\":\"user\",\"content\":[";
    if (!std.mem.startsWith(u8, m, head) or std.mem.startsWith(u8, m, seen_json)) return;
    const at = std.mem.indexOf(u8, m, ",{\"type\":\"text\",\"text\":\"" ++ seen_prefix) orelse return;
    out.add(head);
    out.add(m[at + 1 ..]);
}

/// Message `m` with each image part replaced by a text part saying `note` (plain text, no quotes or
/// backslashes), appended to `out`. Returns how many it replaced.
pub fn strip(m: []const u8, note: []const u8, out: *Buf) usize {
    var rest = m;
    var k: usize = 0;
    while (std.mem.indexOf(u8, rest, "{\"type\":\"image_url\"")) |at| {
        const close = std.mem.indexOfPos(u8, rest, at, "\"}}") orelse break;
        out.add(rest[0..at]);
        out.add("{\"type\":\"text\",\"text\":\"");
        out.add(note);
        out.add("\"}");
        rest = rest[close + 3 ..];
        k += 1;
    }
    out.add(rest);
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
pub fn clipboard(out: *Buf, why: *[]const u8, int: bool) bool {
    const wayland = sys.getenv("WAYLAND_DISPLAY") != null;
    const tool: []const u8 = if (wayland) "wl-paste" else "xclip";
    var pb: [4096]u8 = undefined;
    // never PATH: a sandboxed command may write a project folder on it (sys.systemTool)
    const exe = (sys.systemTool(tool, &pb) orelse {
        why.* = if (wayland) "no wl-paste to read the clipboard (install wl-clipboard)" else "no xclip to read the clipboard (install xclip)";
        return false;
    }).ptr;
    var types = Buf.init(64 << 10);
    defer types.free();
    const list_wl = [_:null]?[*:0]const u8{ exe, "--list-types" };
    const list_x = [_:null]?[*:0]const u8{ exe, "-selection", "clipboard", "-t", "TARGETS", "-o" };
    if (!(capture(if (wayland) &list_wl else &list_x, -1, false, int, &types, 64 << 10, 5000) catch false)) {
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
    if (!(capture(if (wayland) &get_wl else &get_x, -1, false, int, out, max_bytes + 1, 5000) catch false)) {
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

/// Run argv and keep its stdout, at most `cap` bytes; false if it failed or took more than `ms`.
/// `in_fd`: its stdin (-1: /dev/null). `jail`: in the session sandbox (a PDF the model may have
/// written goes through poppler there); else outside it (the user's own clipboard tool). `int`:
/// Ctrl-C kills it (error.Cancel); the clipboard's 5 s leave Ctrl-C to the turn it would interrupt.
pub fn capture(argv: [*:null]const ?[*:0]const u8, in_fd: i32, jail: bool, int: bool, out: *Buf, cap: usize, ms: u64) error{Cancel}!bool {
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return false;
    const Child = struct {
        argv: [*:null]const ?[*:0]const u8,
        in_fd: i32,
        out_fd: i32,
        jail: bool,
        pub fn run(c: *const @This()) noreturn {
            const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
            _ = linux.dup2(if (c.in_fd >= 0) c.in_fd else @intCast(devnull), 0);
            _ = linux.dup2(c.out_fd, 1);
            _ = linux.dup2(@intCast(devnull), 2);
            sys.unblockAll();
            var env: [1024]?[*:0]const u8 = undefined;
            if (c.jail) sandbox.execIn(c.argv, sandbox.envp(sys.envp, &env), "/", -1, false);
            _ = linux.execve(c.argv[0].?, c.argv, sys.childEnvp(sys.envp, &env));
            linux.exit_group(127);
        }
    };
    const pid_rc = sandbox.forkCommand(jail and sandbox.net, &Child{ .argv = argv, .in_fd = in_fd, .out_fd = p[1], .jail = jail });
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.close(p[0]);
        sys.close(p[1]);
        return false;
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    sys.close(p[1]);
    var fd = p[0];
    defer sys.close(fd);
    const deadline = sys.nowNs() + ms * std.time.ns_per_ms;
    var ok = true;
    var cancelled = false;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const now = sys.nowNs();
        if (now >= deadline) {
            ok = false;
            break;
        }
        var fds = [2]linux.pollfd{
            .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (int) sys.sigfd else -1, .events = linux.POLL.IN, .revents = 0 }, // < 0: poll skips it
        };
        const n_ready = sys.check(sys.poll(&fds, 2, @intCast((deadline - now) / std.time.ns_per_ms + 1))) catch |e| {
            if (e == error.Interrupted) continue;
            ok = false;
            break;
        };
        if (n_ready == 0) continue;
        if (fds[1].revents != 0) {
            sys.drainSignals();
            ok = false;
            cancelled = true;
            break;
        }
        if (fd != p[0]) break;
        const n = sys.read(fd, &chunk) catch 0;
        if (n == 0) {
            const rc = linux.pidfd_open(pid, 0);
            if (linux.errno(rc) != .SUCCESS) break;
            fd = @intCast(rc);
            sys.close(p[0]);
            continue;
        }
        if (out.len + n > cap) {
            ok = false;
            break;
        }
        out.add(chunk[0..n]);
    }
    if (!ok) _ = linux.kill(pid, .KILL);
    var status: u32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    if (cancelled) return error.Cancel;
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

test "attach, takeSeen: read's images as one user message, named, then forgotten" {
    defer dropSeen();
    try attach("\x89PNG\r\n\x1a\nA", "a.png");
    try attach("GIF89a", "b \"x\".gif");
    try t.expectError(error.NotImage, attach("%PDF-1.4", "c.pdf"));
    var out = Buf.init(4096);
    defer out.free();
    takeSeen(&out);
    try t.expectEqualStrings("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"[Images from read: a.png, b \\\"x\\\".gif]\"}" ++
        ",{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBORw0KGgpB\"}}" ++
        ",{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/gif;base64,R0lGODlh\"}}]}", out.items());
    try t.expectEqual(@as(usize, 0), seenCount());
    try t.expectEqual(@as(usize, 2), urlBytes(out.items()).n);
}

test "keepOnly: an image taken back leaves the ones before it" {
    dropSeen();
    defer dropSeen();
    try attach("\x89PNG\r\n\x1a\nfirst", "a.png");
    const before = held();
    try attach("\x89PNG\r\n\x1a\nsecond", "b.png");
    keepOnly(before);
    try std.testing.expectEqual(before, held());
    var out = Buf.init(4096);
    defer out.free();
    takeSeen(&out);
    try std.testing.expect(std.mem.indexOf(u8, out.items(), "a.png") != null and std.mem.indexOf(u8, out.items(), "b.png") == null);
}

test "strip: each image part becomes a text part; other messages unchanged" {
    var out = Buf.init(4096);
    defer out.free();
    const m = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"see\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,QQ==\"}},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/gif;base64,Rw==\"}}]}";
    try t.expectEqual(@as(usize, 2), strip(m, "[gone]", &out));
    try t.expectEqualStrings("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"see\"},{\"type\":\"text\",\"text\":\"[gone]\"},{\"type\":\"text\",\"text\":\"[gone]\"}]}", out.items());
    out.reset();
    try t.expectEqual(@as(usize, 0), strip("{\"role\":\"tool\",\"content\":\"x\"}", "[gone]", &out));
    try t.expectEqualStrings("{\"role\":\"tool\",\"content\":\"x\"}", out.items());
}

test "merge: a user message after read's images joins them, its text first" {
    var out = Buf.init(4096);
    defer out.free();
    const seen_msg = seen_json ++ "a.png]\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,QQ==\"}}]}";
    try t.expect(merge(seen_msg, "{\"role\":\"user\",\"content\":\"and \\\"this\\\"?\"}", &out));
    try t.expectEqualStrings("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"and \\\"this\\\"?\"},{\"type\":\"text\",\"text\":\"[Images from read: a.png]\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,QQ==\"}}]}", out.items());
    out.reset();
    try t.expect(merge(seen_msg, "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"[image 1]\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/gif;base64,Rw==\"}}]}", &out));
    try t.expectEqual(@as(usize, 2), urlBytes(out.items()).n);
    out.reset();
    try t.expect(!merge(seen_msg, "{\"role\":\"assistant\",\"content\":\"x\"}", &out));
    try t.expect(!merge("{\"role\":\"user\",\"content\":\"x\"}", "{\"role\":\"user\",\"content\":\"y\"}", &out));
    try t.expectEqual(@as(usize, 0), out.len);
    // unmerge gives the images message back
    try t.expect(merge(seen_msg, "{\"role\":\"user\",\"content\":\"next\"}", &out));
    var back = Buf.init(4096);
    defer back.free();
    unmerge(out.items(), &back);
    try t.expectEqualStrings(seen_msg, back.items());
    back.reset();
    unmerge(seen_msg, &back);
    unmerge("{\"role\":\"user\",\"content\":\"x\"}", &back);
    try t.expectEqual(@as(usize, 0), back.len);
}

test "capture: Ctrl-C stops a poppler run (int), never a clipboard read" {
    var p: [2]i32 = undefined;
    try t.expect(linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true })) == .SUCCESS);
    defer sys.close(p[1]);
    const saved = sys.sigfd;
    defer sys.sigfd = saved;
    sys.sigfd = p[0]; // a pending Ctrl-C
    var out = Buf.init(4096);
    defer out.free();
    const av = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "sleep 0.2; echo hi" };
    _ = linux.write(p[1], "x", 1);
    try t.expect(try capture(&av, -1, false, false, &out, 4096, 5000));
    try t.expectEqualStrings("hi\n", out.items());
    try t.expectError(error.Cancel, capture(&av, -1, false, true, &out, 4096, 5000));
    sys.close(p[0]);
}

test "images: one named in a message still waiting outlives the message sent before it" {
    var o = Buf.init(1 << 16);
    defer o.free();
    defer {
        waiting = false;
        reset();
    }
    _ = try add("\x89PNG\r\n\x1a\n1");
    _ = try add("\x89PNG\r\n\x1a\n2");
    try t.expect(named("see [image 2]") and !named("see [image 3]"));
    waiting = true;
    try t.expectEqual(1, writeParts("[image 1]", &o));
    try t.expectEqual(2, count());
    waiting = false;
    try t.expectEqual(1, writeParts("[image 2]", &o));
    try t.expectEqual(0, count());
}

test "capture: a tool that closes its output and goes on ends at the time limit" {
    var out = Buf.init(4096);
    defer out.free();
    const a = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "echo x; exec >&-; sleep 3" };
    const t0 = sys.nowNs();
    try t.expect(!try capture(&a, -1, false, false, &out, 100, 200));
    try t.expect(sys.nowNs() - t0 < 2 * std.time.ns_per_s);
    const b = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "echo y; exec >&-; sleep 0.1" };
    out.reset();
    try t.expect(try capture(&b, -1, false, false, &out, 100, 5000));
    try t.expectEqualStrings("y\n", out.items());
}
