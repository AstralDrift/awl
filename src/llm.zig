//! OpenAI-compatible chat streaming: SSE events → content, reasoning, tool calls.
const std = @import("std");
const Int = @import("jint.zig").Int;
const Str = @import("jint.zig").Str;
const http = @import("http.zig");
const sys = @import("sys.zig");
const tls = @import("tls.zig");
const linux = std.os.linux;
const ui = @import("ui.zig");
const Buf = @import("buf.zig").Buf;
const redact = @import("redact.zig");

pub const Cfg = struct {
    url: http.Url,
    key: ?[]const u8 = null,
    model: []const u8 = "",
};

/// A tool call's id or name, whole up to max_id bytes (virtual space until used).
/// It was 128 bytes, cut silently: a longer id went back changed and no longer matched itself.
pub const Small = struct {
    m: Buf = Buf.init(max_id),
    n: usize = 0, // m.len, for the callers that read it as a field
    pub fn get(self: *const Small) []const u8 {
        return self.m.items();
    }
    /// False, and nothing added, when it would pass max_id.
    pub fn add(self: *Small, s: []const u8) bool {
        if (s.len > max_id - self.m.len) return false;
        self.m.add(s);
        self.n = self.m.len;
        return true;
    }
    pub fn clear(self: *Small) void {
        self.m.reset();
        self.n = 0;
    }
};

/// The longest id or name kept. A longer one fails the reply (it was cut silently at the buffer's end).
pub const max_id = 1 << 20;
pub const max_calls = 16;
/// AWL_THINK_MAX (tokens, kept as bytes at ~4 per token): stop a reply whose thinking runs past this before it acts. 0 = off.
pub var think_max: usize = 0;
/// AWL_REPEAT (on unless "off"): stop a reply whose reasoning, text or call arguments are stuck repeating (looping()).
pub var repeat_on = true;
pub const Call = struct {
    id: Small = .{},
    name: Small = .{},
    args: Buf = Buf.init(32 << 20),
    rep_next: usize = 0, // the arguments' length at their next look (stuckCall)
    // Gemini's thought signature (tool_calls[i].extra_content.google.thought_signature): sent back
    // with the call exactly as it came, or the next request is refused (400). Virtual space only
    // until a Gemini server sends one.
    sig: Buf = Buf.init(1 << 20),
};

pub const Turn = struct {
    content: Buf = Buf.init(32 << 20),
    reasoning: Buf = Buf.init(32 << 20), // sent back with the turn (AWL_KEEP_REASONING)
    calls: [max_calls]Call = [_]Call{.{}} ** max_calls,
    n: usize = 0,
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    cached_tokens: u64 = 0, // of prompt_tokens, served from the server's prompt cache (0 when it does not say)
    reasoning_bytes: usize = 0,
    length_cut: bool = false,
    finished: bool = false,
    whole: bool = false,
    // The reply started a call past max_calls: the stream was stopped there (a model stuck repeating near-identical
    // calls once wrote 171 in one reply, 17K tokens), and only the first max_calls run.
    overflow: bool = false,
    // Reasoning passed think_max before any content or call (AWL_THINK_MAX): the stream was stopped there.
    think_cut: bool = false,
    // The reasoning or the text was stuck repeating one block (AWL_REPEAT, looping()) before any call: the stream
    // was stopped there, and that buffer cut after the block's first copy. Or a call's arguments were (stuckCall), and
    // nothing is cut. repeat_block: the block's length.
    repeat: Where = .none,
    repeat_block: usize = 0,
    repeat_cut: usize = 0, // bytes the stop cut off (a stopped stream sends no usage)
    rep_next: [2]usize = .{ rep_span, rep_span }, // the reasoning's and the text's length at their next look
    first_ns: u64 = 0, // when the first reasoning, text or call arrived (sys.nowNs), 0 before
    last_ns: u64 = 0, // when the last one arrived: the end of generating, before the usage event and the body's end
    reasoning_tokens: u64 = 0, // of completion_tokens, the server's count of reasoning (0 when it does not say)

    pub fn free(self: *Turn) void {
        self.content.free();
        self.reasoning.free();
        for (&self.calls) |*c| for ([_]*Buf{ &c.args, &c.sig, &c.id.m, &c.name.m }) |b| b.free();
        self.* = .{};
    }

    pub fn reset(self: *Turn) void {
        self.content.reset();
        self.reasoning.reset();
        for (self.calls[0..self.n]) |*c| {
            c.args.reset();
            c.rep_next = 0;
            c.sig.reset();
            c.id.clear();
            c.name.clear();
        }
        self.n = 0;
        self.prompt_tokens = 0;
        self.completion_tokens = 0;
        self.cached_tokens = 0;
        self.reasoning_bytes = 0;
        self.length_cut = false;
        self.finished = false;
        self.whole = false;
        self.overflow = false;
        self.think_cut = false;
        self.repeat = .none;
        self.repeat_block = 0;
        self.repeat_cut = 0;
        self.rep_next = .{ rep_span, rep_span };
        self.first_ns = 0;
        self.last_ns = 0;
        self.reasoning_tokens = 0;
    }
};

const Chunk = struct {
    choices: []const struct {
        delta: struct {
            content: ?Str = null,
            reasoning_content: ?Str = null,
            reasoning: ?Str = null,
            tool_calls: ?[]const struct {
                index: ?Int(usize) = null,
                id: ?Str = null,
                function: ?struct {
                    name: ?Str = null,
                    arguments: ?Str = null,
                } = null,
                extra_content: ?struct { google: ?struct { thought_signature: ?Str = null } = null } = null,
            } = null,
        } = .{},
        finish_reason: ?Str = null,
    } = &.{},
    usage: ?struct {
        prompt_tokens: Int(u64) = .{ .v = 0 },
        completion_tokens: Int(u64) = .{ .v = 0 },
        completion_tokens_details: ?struct { reasoning_tokens: ?Int(u64) = null } = null,
        prompt_tokens_details: ?struct { cached_tokens: ?Int(u64) = null } = null, // OpenAI, OpenRouter, vLLM
        prompt_cache_hit_tokens: ?Int(u64) = null, // DeepSeek
    } = null,
    @"error": ?struct { message: ?Str = null } = null,
};

var scratch: [256 * 1024]u8 = undefined;

pub const Error = http.Error || error{ Status, Server, Budget }; // Budget: agent.zig's, a request the run's token budget has no room for

/// Status/error detail for the last failure (for messages).
pub var detail: [512]u8 = undefined;
/// HTTP status of the last non-200 reply (0 when the failure was not an HTTP status).
pub var last_status: u16 = 0;
pub var detail_len: usize = 0;
/// The wait the last non-200 reply asked for (Retry-After, retry-after-ms), in ms; null when it named none.
pub var retry_ms: ?u64 = null;
const Refusal = struct { status: u16, event: bool, len: usize, text: [detail.len]u8 };
pub fn refusal() Refusal {
    return .{ .status = last_status, .event = err_event, .len = detail_len, .text = detail };
}
pub fn restore(r: Refusal) void {
    last_status, err_event, detail_len, detail = .{ r.status, r.event, r.len, r.text };
}
/// The last failure's error code says the plan's quota or credit is spent: no retry can succeed.
pub var spent = false;
/// The last failure was the server's chat template raising (llama.cpp: HTTP 500 "Jinja Exception"): the same
/// request raises it again, so it is no transient 500.
pub var template_err = false;
/// The last error.Server was an error event in the stream, its message in detail; not a stream that broke
/// (not SSE, an event that does not parse), whose detail is the server's raw bytes.
pub var err_event = false;
/// The last error.Server comes again on the same request (a tool call id or name over 1 MB): not retried.
pub var lasting = false;
/// What to do about a 401 when no key was sent: the gateway key goes to this machine only (auth.zig).
pub const need_key = "the server wants a key: `awl setup` asks for it and keeps it (or export AWL_KEY=YOUR_KEY)";

const fit = @import("fit.zig");

pub fn said() []const u8 {
    const S = struct {
        var b = Buf.init(4096);
    };
    const d = detail[0..detail_len];
    const at = std.mem.indexOf(u8, d, "\"message\"") orelse return d;
    const body = std.mem.indexOfScalar(u8, d, '{') orelse return d;
    if (body > at) return d;
    var i = at + "\"message\"".len;
    while (i < d.len and (d[i] == ' ' or d[i] == ':')) i += 1;
    if (i >= d.len or d[i] != '"') return d;
    var m: [detail.len]u8 = undefined;
    const text = std.mem.trim(u8, @import("agents.zig").unquote(d[i + 1 ..], &m), " \r\n");
    if (text.len == 0) return d;
    var shown = Buf.init(4096);
    defer shown.free();
    _ = fit.addRow(&shown, d[0..body], std.math.maxInt(usize));
    _ = fit.addRow(&shown, text, std.math.maxInt(usize));
    S.b.reset();
    redact.addWithheld(&S.b, shown.items(), key, false);
    return S.b.items();
}

test "said: the message out of the server's JSON; other text as it is; a key an escape split stays masked" {
    const t = std.testing;
    const was = redact.on;
    defer redact.on = was;
    defer detail_len = 0;
    redact.on = true;
    for ([_][2][]const u8{
        .{ "HTTP 401: {\"error\": {\"message\": \"Invalid \\\"API\\\" key\", \"code\": 1}}", "HTTP 401: Invalid \"API\" key" },
        .{ "HTTP 500: {\"message\":\"cut off he", "HTTP 500: cut off he" },
        .{ "HTTP 500: {\"message\":\"at line 9\\nbad role\"}", "HTTP 500: at line 9 bad role" },
        .{ "HTTP 500: {\"message\":\"a\\u009b31m \\u001b]0;T\\u0007b\\u007f\"}", "HTTP 500: a 31m  ]0;T b " },
        .{ "HTTP 502: <html>Bad gateway", "HTTP 502: <html>Bad gateway" },
        .{ "HTTP 400: {\"message\": {\"a\": 1}}", "HTTP 400: {\"message\": {\"a\": 1}}" },
        .{ "HTTP 401: {\"message\": \"bad key ghp\\u005fabcdefghijklmnopqrstuvwxyz0123456789\"}", "HTTP 401: bad key " ++ redact.marker },
    }) |c| {
        setDetail(c[0], false);
        try t.expectEqualStrings(c[1], said());
    }
}

test "the key of the request: no part of it in the detail, cut by the server, by the limit or split by an escape" {
    const t = std.testing;
    const was = redact.on;
    defer redact.on = was;
    defer detail_len = 0;
    defer key = "";
    redact.on = true;
    key = "plain/key-of-no-shape";
    var turn = Turn{};
    try t.expectError(error.Server, event("{\"error\":{\"message\":\"bad key plain/key-of", &turn));
    try t.expectEqualStrings("{\"error\":{\"message\":\"bad key [REDACTED]", detail[0..detail_len]);
    try t.expectError(error.Server, event("{\"error\":{\"message\":\"bad key sk" ++ "-proj-Q7d9KfL2", &turn));
    try t.expectEqualStrings("{\"error\":{\"message\":\"bad key ", detail[0..detail_len]);
    try t.expectError(error.Server, event("oops", &turn));
    try t.expectEqualStrings("oops", detail[0..detail_len]);
    setDetail("HTTP 401: {\"message\":\"bad key plain\\/key-of-no-shape, plain\\/key", false);
    try t.expectEqualStrings("HTTP 401: bad key [REDACTED], [REDACTED]", said());
    setDetail("x" ** (detail.len - 3) ++ "plain/key-of-no-shape refused", false);
    try t.expectEqualStrings("x" ** (detail.len - 3), detail[0..detail_len]);
}
var key: []const u8 = ""; // the key of the request in progress

/// Keep `s`, what the server said, for the screen and the session's records. Servers quote the key
/// they refuse: it is withheld whatever its shape (8 bytes or more: a stand-in such as "none" is no
/// secret), and so are the shapes redact.zig knows, before the text is cut.
fn setDetail(s: []const u8, cut: bool) void {
    var b = Buf.init(s.len * 2);
    defer b.free();
    redact.addWithheld(&b, s, key, cut);
    const kept = redact.wholeMarkers(b.items(), detail.len);
    detail_len = kept.len;
    @memcpy(detail[0..kept.len], kept);
}

// The model server's connection, kept open between requests (HTTP/1.1 keep-alive): a turn then costs
// no TCP connect and no TLS handshake (over the internet about 25 ms each; measured against OpenRouter).
var kept_fd: sys.fd_t = -1;
var kept_epoch: u32 = 0;
var kept_at: u64 = 0; // boot clock (counts suspend) when the connection last finished a response
/// A connection idle longer is not reused: one a NAT, a network change or a suspend killed silently looks idle
/// to poll, and a request on it would wait out AWL_TIMEOUT instead of the 15 s a new connect is allowed.
/// Within an agent's loop turns come far faster; llama.cpp closes idle connections after 5 s anyway.
const max_idle_ns: u64 = 30 * std.time.ns_per_s;

fn bootNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.BOOTTIME, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}
var kept_tls = false;
pub var connected_here = false;
var kept_port: u16 = 0;
var kept_host_b: [256]u8 = undefined;
var kept_host: []const u8 = "";

/// A socket to the model server and whether it was kept from an earlier request.
fn open(u: http.Url) Error!struct { fd: sys.fd_t, reused: bool } {
    @import("listing.zig").waitOrCancel() catch |e| if (e == error.Cancel) return e;
    if (kept_fd >= 0) {
        if (kept_tls == u.tls and kept_port == u.port and std.mem.eql(u8, kept_host, u.host) and
            (!u.tls or tls.epoch == kept_epoch) and bootNs() -| kept_at < max_idle_ns and idle(kept_fd)) return .{ .fd = kept_fd, .reused = true };
        drop();
    }
    connected_here = true;
    const fd = try http.connect(u);
    kept_fd = fd;
    kept_epoch = tls.epoch;
    kept_tls = u.tls;
    kept_port = u.port;
    const n = @min(u.host.len, kept_host_b.len);
    @memcpy(kept_host_b[0..n], u.host[0..n]);
    kept_host = kept_host_b[0..n];
    return .{ .fd = fd, .reused = false };
}

pub const Kept = struct { at: u64, tls: bool, port: u16, host_n: usize, host: [kept_host_b.len]u8 };

pub fn lend(k: *Kept) ?sys.fd_t {
    if (kept_fd < 0) return null;
    k.* = .{ .at = kept_at, .tls = kept_tls, .port = kept_port, .host_n = kept_host.len, .host = kept_host_b };
    return kept_fd;
}

pub fn adopt(fd: sys.fd_t, k: *const Kept, tls_state: *const tls.State) void {
    if (k.tls) tls.load(tls_state, fd);
    kept_fd, kept_epoch, kept_at, kept_tls, kept_port, kept_host_b = .{ fd, tls.epoch, k.at, k.tls, k.port, k.host };
    kept_host = kept_host_b[0..k.host_n];
}

/// Nothing to read on a kept socket: the server has not closed it (a server ends idle connections after its
/// own timeout, llama.cpp's after 5 s) and sent nothing out of turn.
fn idle(fd: sys.fd_t) bool {
    var p = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return (sys.check(sys.poll(&p, 1, 0)) catch return false) == 0;
}

fn drop() void {
    if (kept_fd >= 0) shut(kept_fd);
    kept_fd = -1;
}

/// End the connection for the server too: a forked waiter (sandbox.execIn, a background job's drainer) holds a
/// copy of the socket, and a close alone would leave the server generating (and billing) the reply nobody reads.
fn shut(fd: sys.fd_t) void {
    _ = linux.shutdown(fd, linux.SHUT.RDWR);
    sys.close(fd);
}

/// After a request: keep the socket when the response was read to its end, else close it.
fn release(r: *http.Response) void {
    if (r.fd == kept_fd and r.reusable()) {
        r.fd = -1;
        kept_at = bootNs();
    } else if (r.fd >= 0) {
        if (r.fd == kept_fd) kept_fd = -1;
        _ = linux.shutdown(r.fd, linux.SHUT.RDWR); // r.deinit closes it
    }
    r.deinit();
}

/// Send the request and read the response head. A kept connection the server closed in the meantime
/// fails before any byte of a response: the request goes again on a new connection, at once.
fn request(cfg: Cfg, method: []const u8, path: []const u8, body: []const []const u8) Error!http.Response {
    var c = try open(cfg.url);
    var r = http.Response{ .fd = c.fd, .tls = cfg.url.tls };
    if (sendHead(cfg, &r, method, path, body)) |_| return r else |e| {
        const stale = c.reused and r.status == 0 and (e == error.Closed or e == error.Lost);
        release(&r);
        if (!stale) return e;
    }
    c = try open(cfg.url);
    r = .{ .fd = c.fd, .tls = cfg.url.tls };
    sendHead(cfg, &r, method, path, body) catch |e| {
        release(&r);
        return e;
    };
    return r;
}

fn sendHead(cfg: Cfg, r: *http.Response, method: []const u8, path: []const u8, body: []const []const u8) Error!void {
    http.send(r.fd, cfg.url, method, path, cfg.key, body, true) catch |e| if (e != error.Closed) return e;
    try r.readHead();
}

pub var late_by: u64 = 0;
pub var no_later: u64 = 0;

pub fn stream(cfg: Cfg, body: []const []const u8, t: *Turn) Error!void {
    last_status = 0;
    retry_ms = null;
    spent = false;
    template_err = false;
    err_event = false;
    lasting = false;
    key = cfg.key orelse "";
    const was = http.Limits.now();
    defer was.restore();
    http.at_most = no_later;
    defer http.at_most = 0;
    http.until = if (no_later != 0) no_later else late_by;
    var r = try request(cfg, "POST", "/chat/completions", body);
    defer release(&r);
    if (r.status != 200) {
        var eb = Buf.init(4096);
        defer eb.free();
        eb.print("HTTP {d}: ", .{r.status});
        http.giveUpAfter(sys.nowNs());
        while (try r.body()) |b| {
            eb.add(b);
            if (eb.full()) break;
        }
        setDetail(eb.items(), eb.full());
        last_status = r.status;
        retry_ms = r.retry_ms orelse hintMs(eb.items());
        spent = quotaGone(eb.items()); // the whole body read: detail keeps 512 bytes, the code may come after
        template_err = std.mem.indexOf(u8, eb.items(), "Jinja Exception") != null;
        return error.Status;
    }
    var events: usize = 0;
    var first: [200]u8 = undefined;
    var first_n: usize = 0;
    var first_cut = false;
    while (r.nextLine() catch |e| if (t.whole and e == error.Closed or t.finished and e == error.Timeout or (t.whole or t.finished) and e == error.Lost) null else return e) |line| {
        if (first_n == 0 and line.len > 0) {
            first_n = @min(line.len, first.len);
            @memcpy(first[0..first_n], line[0..first_n]);
            first_cut = line.len > first.len;
        }
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        events += 1;
        const data = std.mem.trim(u8, line[5..], " ");
        if (std.mem.eql(u8, data, "[DONE]")) {
            t.whole = true;
            // the body's end (a chunked stream's last chunk), so the connection can be kept; a body that ends
            // only when the server closes is never kept, so it is not waited for
            // A server that holds the stream open after [DONE] costs at most 250 ms: then the connection is
            // dropped (not done, so not kept) and the turn goes on.
            if (r.chunked or r.left != null) {
                http.idle_ms = 250;
                http.giveUpAfter(sys.nowNs());
                while (r.body() catch |e| {
                    if (e == error.Cancel) return e;
                    break;
                }) |_| if (http.tooLate()) break;
            }
            break;
        }
        const heard = t.last_ns;
        try event(data, t);
        if (t.last_ns != heard) http.giveUpAfter(sys.nowNs());
        if (http.at_most != 0 and !t.whole and !t.finished and http.tooLate()) return error.Timeout;
        if (t.overflow or t.think_cut or t.repeat != .none) return; // closing the connection makes the server stop generating
    }
    if (events == 0) { // a 200 that is not an event stream (stream: true ignored, a proxy's page): not an empty reply
        var tmp: [300]u8 = undefined;
        setDetail(std.fmt.bufPrint(&tmp, "the server sent no event stream (not SSE): {s}", .{first[0..first_n]}) catch "no event stream", first_cut);
        return error.Server;
    }
    if (!t.whole) return error.Closed;
}

/// A token count as the server gave it, 32 bits at most: every sum and product made of counts (the
/// budget, the meter, the context's share) stays far inside 64.
fn tokenCount(n: Int(u64)) u64 {
    return @min(n.v, std.math.maxInt(u32));
}

fn event(data: []const u8, t: *Turn) Error!void {
    @import("agents.zig").beat();
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    // An event bigger than the scratch (a server that sends whole tool arguments in one delta,
    // a buffering proxy) gets heap pages for this one parse instead of failing the run.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = if (data.len * 4 > scratch.len) arena.allocator() else fba.allocator();
    const c = std.json.parseFromSliceLeaky(Chunk, alloc, data, .{ .ignore_unknown_fields = true }) catch {
        setDetail(data, std.mem.startsWith(u8, data, "{") and !std.mem.endsWith(u8, data, "}"));
        return error.Server;
    };
    if (c.@"error") |e| {
        setDetail(if (e.message) |x| x.v else data, false);
        err_event = true;
        retry_ms = hintMs(data);
        spent = quotaGone(data);
        return error.Server;
    }
    if (c.choices.len > 0) t.whole = t.finished;
    if (c.usage) |u| {
        t.whole = t.whole or c.choices.len == 0 and (t.content.len > 0 or t.n > 0);
        t.prompt_tokens = tokenCount(u.prompt_tokens);
        t.completion_tokens = tokenCount(u.completion_tokens);
        if (u.completion_tokens_details) |d| {
            if (d.reasoning_tokens) |x| t.reasoning_tokens = tokenCount(x);
        }
        if (u.prompt_tokens_details) |d| {
            if (d.cached_tokens) |x| t.cached_tokens = tokenCount(x);
        }
        if (u.prompt_cache_hit_tokens) |x| t.cached_tokens = tokenCount(x);
    }
    for (c.choices) |ch| {
        const d = ch.delta;
        // A role-only or empty delta comes before the server has generated anything: not the first token.
        const called = for (d.tool_calls orelse &.{}) |x| {
            const f = x.function orelse continue;
            if ((if (f.name) |s| s.v.len > 0 else false) or (if (f.arguments) |s| s.v.len > 0 else false)) break true;
        } else false;
        if (called or (if (d.reasoning_content orelse d.reasoning) |x| x.v.len > 0 else false) or (if (d.content) |x| x.v.len > 0 else false)) {
            t.last_ns = sys.nowNs();
            if (t.first_ns == 0) t.first_ns = t.last_ns;
        }
        if (d.reasoning_content orelse d.reasoning) |rs| {
            const s = rs.v;
            t.reasoning_bytes += s.len;
            t.reasoning.add(s);
            ui.reasoning(s);
            if (think_max > 0 and t.reasoning_bytes > think_max and t.n == 0 and t.content.len == 0) {
                t.think_cut = true;
                return;
            }
            if (stuck(t, &t.reasoning, .reasoning)) return;
        }
        if (d.content) |cs| if (cs.v.len > 0) {
            const s = cs.v;
            t.content.add(s);
            ui.content(s);
            if (stuck(t, &t.content, .content)) return;
        };
        if (d.tool_calls) |tcs| for (tcs) |tc| {
            // No index (Gemini, some others): a delta with a new id, or a name when the last call has one
            // already (Gemini sends each call whole, its id sometimes empty), opens the next call; the
            // rest continue the last one.
            // An id for a last call that has none yet is that call's id, arriving after its name.
            const new_id = tc.id != null and tc.id.?.v.len > 0 and t.n > 0 and t.calls[t.n - 1].id.n > 0 and !std.mem.eql(u8, t.calls[t.n - 1].id.get(), tc.id.?.v);
            const named = if (tc.function) |f| f.name != null and f.name.?.v.len > 0 else false;
            const new_name = named and t.n > 0 and t.calls[t.n - 1].name.n > 0;
            const i = if (tc.index) |x| x.v else if (t.n == 0) 0 else if (new_id or new_name) t.n else t.n - 1;
            if (i >= max_calls) {
                t.overflow = true;
                return;
            }
            if (i >= t.n) t.n = i + 1;
            const call = &t.calls[i];
            var fits = true;
            if (tc.id) |id| if (call.id.n == 0) {
                fits = call.id.add(id.v);
            };
            if (tc.extra_content) |x| if (x.google) |g| if (g.thought_signature) |sg| call.sig.add(sg.v);
            if (tc.function) |f| {
                if (f.name) |n| fits = call.name.add(n.v) and fits;
                if (f.arguments) |a| {
                    call.args.add(a.v);
                    if (fits and stuckCall(t, call)) return;
                }
                ui.forming(call.name.get(), call.args.len);
            }
            if (!fits) { // nothing a tool call needs is this long: a broken or hostile server
                setDetail("a tool call id or name longer than 1 MB", false);
                lasting = true;
                return error.Server;
            }
        };
        if (ch.finish_reason) |f| {
            const filtered = std.mem.eql(u8, f.v, "content_filter");
            if (filtered or brokenOff(f.v)) {
                var b: [128]u8 = undefined;
                setDetail(std.fmt.bufPrint(&b, "{s} (finish_reason {s})", .{ if (filtered) "the server's content filter stopped the reply" else "the server broke off its reply", f.v }) catch f.v, false);
                lasting = filtered;
                return error.Server;
            }
            t.finished = t.finished or f.v.len > 0;
            t.whole = t.finished;
            t.length_cut = t.length_cut or std.mem.eql(u8, f.v, "length");
        }
    }
}

fn brokenOff(finish: []const u8) bool {
    for ([_][]const u8{ "error", "abort", "insufficient_system_resource" }) |s| if (std.mem.eql(u8, finish, s)) return true;
    return false;
}

test "a finish_reason that names a failure fails the reply, whole calls or not; an unknown one ends it" {
    const t = std.testing;
    defer detail_len = 0;
    defer lasting = false;
    for ([_][]const u8{ "error", "abort", "insufficient_system_resource", "content_filter", "stop", "eos", "tool_calls" }, 0..) |f, i| {
        var turn = Turn{};
        lasting = false;
        var b: [256]u8 = undefined;
        const got = event(try std.fmt.bufPrint(&b, "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"function\":{{\"name\":\"n\",\"arguments\":\"{{}}\"}}}}]}},\"finish_reason\":\"{s}\"}}]}}", .{f}), &turn);
        if (i < 4) {
            try t.expectError(error.Server, got);
            try t.expect(!turn.whole and std.mem.indexOf(u8, said(), f) != null);
        } else {
            try got;
            try t.expect(turn.whole);
        }
        try t.expectEqual(i == 3, lasting);
    }
}

pub const Where = enum { none, reasoning, content, bash, args };

/// A call's arguments loop for this many bytes, whatever the tool: the reply is stopped. High on purpose, since a
/// call can carry any data (zeros, a table's blank rows): twice what Linux takes as one bash command, so repetition
/// that a command could still carry runs, while a loop with no end is stopped. In 17,717 calls saved from
/// real runs the longest such stretch was 154 bytes.
pub const rep_args = 256 << 10;

/// After `call`'s arguments grew: stop the stream when they are stuck repeating, before any call of the reply runs.
/// Either the repeated run is rep_args long, or a bash command ends in a loop and is already too long to start.
fn stuckCall(t: *Turn, call: *Call) bool {
    const argv_max = 32 * std.heap.pageSize();
    const bash = std.mem.eql(u8, call.name.get(), "bash");
    const b = call.args.items();
    const floor: usize = if (bash) rep_span_short else rep_args;
    if (!repeat_on or b.len < @max(floor, call.rep_next)) return false;
    call.rep_next = b.len + rep_span;
    const l = looping(b) orelse return false;
    const rows = std.mem.indexOf(u8, b[l.start..][0 .. l.block + 1], "\\n") != null;
    const most: usize = if (bash and !rows) rep_span_short else rep_args;
    t.repeat = if (bash and tooLarge(b, argv_max)) .bash else if (b.len - l.start >= most) .args else return false;
    t.repeat_block = l.block;
    return true;
}

pub fn cutLoop(t: *Turn) void {
    if (!repeat_on or !t.length_cut or t.n == 0 or t.repeat != .none) return;
    const l = looping(t.calls[t.n - 1].args.items()) orelse return;
    t.repeat = .args;
    t.repeat_block = l.block;
}

/// Bash receives the command as one argv entry. Linux limits it to 32 pages
/// including NUL. Only count the first command string, conservatively counting
/// JSON escapes, so even a long encoded fixture can still run.
fn tooLarge(args: []const u8, limit: usize) bool {
    const ws = " \t\n\r";
    var rest = std.mem.trimStart(u8, args, ws);
    if (rest.len == 0 or rest[0] != '{') return false;
    while (true) {
        rest = std.mem.trimStart(u8, rest[1..], ws);
        if (rest.len == 0 or rest[0] != '"') return false;
        const end = valueEnd(rest, 0) orelse return false;
        const command = std.mem.eql(u8, rest[0..end], "\"command\"");
        rest = std.mem.trimStart(u8, rest[end..], ws);
        if (rest.len == 0 or rest[0] != ':') return false;
        rest = std.mem.trimStart(u8, rest[1..], ws);
        if (command) {
            if (rest.len == 0 or rest[0] != '"') return false;
            rest = rest[1..];
            break;
        }
        rest = std.mem.trimStart(u8, rest[valueEnd(rest, 0) orelse return false ..], ws);
        if (rest.len == 0 or rest[0] != ',') return false;
    }
    var count: usize = 0;
    while (rest.len != 0) {
        if (rest[0] == '"') break;
        const n: usize = if (rest[0] != '\\') 1 else if (rest.len > 1 and rest[1] == 'u') 6 else 2;
        if (rest.len < n) break;
        rest = rest[n..];
        count += 1;
        if (count >= limit) return true;
    }
    return false;
}

test "bash guard counts command bytes, not JSON length or other fields" {
    try std.testing.expect(tooLarge("{\"timeout\":1,\"background\":false,\"command\":\"abcd", 4));
    try std.testing.expect(!tooLarge("{\"other\":{\"command\":\"abcdef\"},\"command\":\"a\"", 4));
    try std.testing.expect(!tooLarge("{\"timeout\":1,\"command\":", 4));
    try std.testing.expect(tooLarge("{ \"command\" : \"abcd", 4));
    try std.testing.expect(!tooLarge("{\"command\":\"abc\",\"other\":\"long\"", 4));
    try std.testing.expect(!tooLarge("{\"command\":\"a\\n\\u0061", 4));
    try std.testing.expect(!tooLarge("{\"command\":\"abc\\", 4));
    try std.testing.expect(!tooLarge("{\"content\":\"abcd", 4));
}

// A reply stuck in a loop (AWL_REPEAT): the tail of its reasoning or text is one block of at least rep_block bytes
// back to back, rep_copies times or more, over at least rep_span bytes. Prose, tables and code repeat lines, not
// kilobytes of the same passage word for word; a loop runs on to the token cap (a Qwen reply ran 69K tokens).
// The span's floor keeps a short line said many times (a log's same line, a zero-filled array) under it.
pub const rep_block = 200;
pub const rep_copies = 4;
pub const rep_span = 4096;
pub const rep_span_short = 16384; // the span for a block made of a shorter unit (a JSON array of one object, a blank grid)
const rep_max = 8192; // the longest block looked for (a looping paragraph is a few hundred bytes to 2 KB)
const rep_every = 512; // bytes between looks: each costs about rep_max, so the stream pays about 16 times its length
const rep_needle = 32;

/// After `b` grew: stop the stream when its tail is stuck repeating (no call started yet: a call's text is not
/// looked at), cutting `b` after the block's first copy.
fn stuck(t: *Turn, b: *Buf, w: Where) bool {
    const k = @intFromEnum(w) - 1;
    if (!repeat_on or t.n > 0 or b.len < t.rep_next[k]) return false;
    t.rep_next[k] = b.len + rep_every;
    const l = looping(b.items()) orelse return false;
    // Any rotation of the block repeats, so the run may start a few bytes into the text before it (". " before a
    // copy that ends ". "): the cut moves on to just after a space or newline, 64 bytes at most, then a whole character.
    const x = b.items();
    var keep = l.start + l.block;
    var m: usize = 0;
    while (keep < x.len and m < 64 and !std.ascii.isWhitespace(x[keep - 1])) : (m += 1) keep += 1;
    if (m == 64 and !std.ascii.isWhitespace(x[keep - 1])) keep -= 64;
    while (keep < x.len and x[keep] & 0xC0 == 0x80) keep += 1;
    t.repeat_cut += x.len - keep; // generated (and billed) but not kept: the token estimate counts it
    b.truncate(keep);
    t.repeat = w;
    t.repeat_block = l.block;
    return true;
}

pub const Loop = struct { block: usize, start: usize }; // start: where the repeated run begins

/// The tail of `b` is one block repeated (the rule above): the block's length and where the run of copies starts.
/// Candidate lengths are the distances back to earlier copies of the last rep_needle bytes, shortest first.
pub fn looping(b: []const u8) ?Loop {
    if (b.len < rep_span) return null;
    const end = b.len - rep_needle;
    const needle = b[end..];
    const lo = end -| rep_max;
    var at = b.len - rep_block; // an earlier copy must start rep_block or more before `end`
    var tries: usize = 0;
    while (tries < 256) : (tries += 1) {
        const i = lo + (std.mem.lastIndexOf(u8, b[lo..at], needle) orelse return null);
        const p = end - i;
        const span = @max(rep_copies * p, rep_span);
        if (span > b.len) return null; // a longer block needs a longer span still
        if (std.mem.eql(u8, b[b.len - span + p ..], b[b.len - span .. b.len - p])) {
            // A block whose own period is under rep_block (one byte, "ab", a JSON object or a grid row said over
            // and over) is what a table, a fixture or ASCII art is made of: a loop only past rep_span_short.
            var q: usize = 1;
            while (q < rep_block and !std.mem.eql(u8, b[b.len - span + q ..], b[b.len - span .. b.len - q])) q += 1;
            if (q < rep_block and (b.len < rep_span_short or !std.mem.eql(u8, b[b.len - rep_span_short + q ..], b[b.len - rep_span_short .. b.len - q]))) return null;
            var s = b.len - span;
            while (s > 0 and b[s - 1] == b[s - 1 + p]) s -= 1;
            return .{ .block = p, .start = s };
        }
        at = i + rep_needle - 1;
    }
    return null;
}

/// `vision`: whether the listing says the model takes images (llama.cpp's "capabilities", OpenRouter's
/// "input_modalities"); null when it does not say.
pub const ModelInfo = struct { id: []const u8, ctx: u64, vision: ?bool = null };

/// The model to use, from GET /v1/models: `want` (AWL_MODEL) when the server lists it, else the first
/// one. The id is copied into `out`; ctx is the context length the server reports for that model, or 0.
/// A wanted model the list does not name keeps a single-model server's one length (vLLM's
/// --served-model-name alias is a common case) and is otherwise unknown (AWL_CTX sets it).
pub fn pickModel(cfg: Cfg, want: ?[]const u8, out: []u8) Error!ModelInfo {
    var ids = Buf.init(1 << 20);
    defer ids.free();
    var list: [1024]ModelInfo = undefined;
    const l = try models(cfg, &ids, &list);
    var pick = l[0];
    if (want) |w| {
        pick.ctx = if (l.len == 1) l[0].ctx else 0;
        pick.vision = if (l.len == 1) l[0].vision else null;
        for (l) |m| if (std.mem.eql(u8, m.id, w)) {
            pick = m;
            break;
        };
    }
    const n = @min(out.len, pick.id.len);
    @memcpy(out[0..n], pick.id[0..n]);
    return .{ .id = out[0..n], .ctx = pick.ctx, .vision = pick.vision };
}

/// Every model GET /v1/models lists (at most out.len); ids are copied into `ids`.
pub fn models(cfg: Cfg, ids: *Buf, out: []ModelInfo) Error![]ModelInfo {
    const was = http.Limits.now();
    defer was.restore();
    http.giveUpAfter(sys.nowNs());
    var r = try request(cfg, "GET", "/models", &.{});
    defer release(&r);
    var b = Buf.init(16 << 20); // OpenRouter lists hundreds, with descriptions
    defer b.free();
    while (try r.body()) |x| {
        b.add(x);
        if (b.full()) break;
    }
    last_status = r.status;
    if (r.status != 200) return error.Status;
    return parseModels(b.items(), ids, out);
}

/// A list of strings in a model listing: whether it names one of `yes` (null: not such a list).
/// Any other shape is skipped, not an error: the listing still gives its models.
const Says = struct {
    v: ?bool = null,
    pub fn jsonParse(a: std.mem.Allocator, src: anytype, o: std.json.ParseOptions) !Says {
        if (try src.peekNextTokenType() != .array_begin) {
            try src.skipValue();
            return .{};
        }
        _ = try src.next();
        var r: ?bool = false;
        while (try src.peekNextTokenType() != .array_end) {
            switch (try src.peekNextTokenType()) {
                .string => {},
                .object_end, .end_of_document => return error.SyntaxError,
                else => {
                    try src.skipValue();
                    r = null;
                    continue;
                },
            }
            const x = (try Str.jsonParse(a, src, o)).v;
            for ([_][]const u8{ "image", "multimodal", "vision" }) |y| {
                if (r != null and std.mem.eql(u8, x, y)) r = true;
            }
        }
        _ = try src.next();
        return .{ .v = r };
    }
};

/// OpenRouter's "architecture": its input_modalities; anything else (a string) says nothing.
const Arch = struct {
    v: ?bool = null,
    pub fn jsonParse(a: std.mem.Allocator, src: anytype, o: std.json.ParseOptions) !Arch {
        if (try src.peekNextTokenType() != .object_begin) {
            try src.skipValue();
            return .{};
        }
        _ = try src.next();
        var r = Arch{};
        while (try src.peekNextTokenType() != .object_end) {
            if (std.mem.eql(u8, (try Str.jsonParse(a, src, o)).v, "input_modalities")) r.v = (try Says.jsonParse(a, src, o)).v else try src.skipValue();
        }
        _ = try src.next();
        return r;
    }
};

fn parseModels(body: []const u8, ids: *Buf, out: []ModelInfo) Error![]ModelInfo {
    // heap pages for this one parse: a long listing (OpenRouter's hundreds) does not fit the scratch
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const M = struct {
        data: []const struct { id: Str, max_model_len: ?Int(u64) = null, context_length: ?Int(u64) = null, architecture: Arch = .{} } = &.{},
        models: ?[]const struct { name: Str = .{ .v = "" }, model: Str = .{ .v = "" }, capabilities: Says = .{} } = null, // llama.cpp
    };
    const m = std.json.parseFromSliceLeaky(M, arena.allocator(), body, .{ .ignore_unknown_fields = true }) catch return error.Server;
    if (m.data.len == 0) return error.Server;
    const ms = m.models orelse &.{};
    const k = @min(out.len, m.data.len);
    for (m.data[0..k], 0..) |d, i| {
        const start = ids.len;
        // The Gemini API lists "models/gemini-…" and takes the bare name.
        ids.add(if (std.mem.startsWith(u8, d.id.v, "models/")) d.id.v[7..] else d.id.v);
        var vision = d.architecture.v;
        for (ms) |x| {
            const same = std.mem.eql(u8, x.name.v, d.id.v) or std.mem.eql(u8, x.model.v, d.id.v) or (ms.len == 1 and m.data.len == 1);
            if (vision == null and same) vision = x.capabilities.v;
        }
        out[i] = .{ .id = ids.items()[start..ids.len], .ctx = if (d.max_model_len orelse d.context_length) |c| c.v else 0, .vision = vision };
    }
    return out[0..k];
}

/// A tool call the model wrote into its reply text instead of the tool_calls field: the server's
/// tool-call parser missed it (a parser flag that does not match the model, a call after a long
/// reasoning block, a slightly different format), so nothing ran. Only a call that ends the reply
/// counts: after it come only whitespace, its closing tag and a `</think>`, so prose that shows an
/// example call and goes on is not one. Formats:
/// - Hermes / Qwen `<tool_call>{"name": ...}</tool_call>`, GLM `<tool_call>NAME<arg_key>...</tool_call>`;
///   a `<tool_call>` example in a code fence is not one. Mistral v11 `[TOOL_CALLS]NAME[ARGS]{...}` (prose
///   may come before these tags on their line).
/// - Qwen3-Coder `<function=NAME><parameter=...>...</function>`, with or without `<tool_call>` around it.
/// - A JSON object, or an array of them, alone on its lines or after `[TOOL_CALLS]` (Mistral) or
///   `<|python_tag|>` (Llama 3, its JSON form only), that ends
///   the reply (in a code fence too: a model that leaks JSON often fences it), with "name" and "arguments"
///   (or "parameters") at its top level or in a top-level "function". A tool's schema (a "description",
///   or parameters with "properties" or "type": "object") is not a call.
/// `name` is the tool the text names; the caller checks that it is one of its tools.
pub const TextCall = struct { format: []const u8, name: []const u8 };

pub fn textToolCall(text: []const u8) ?TextCall {
    const ws = " \t\r\n";
    var t = std.mem.trimEnd(u8, text, ws);
    if (std.mem.endsWith(u8, t, "</think>")) t = std.mem.trimEnd(u8, t[0 .. t.len - "</think>".len], ws);
    // Hermes / GLM / <tool_call> around Qwen3-Coder: the last opener, or (when the reply ends with
    // </tool_call>) an earlier one whose block is the whole rest of the reply, as when an argument's
    // value holds a <tool_call> tag itself
    var end = t.len;
    var tries: u8 = 0;
    while (std.mem.lastIndexOf(u8, t[0..end], "<tool_call>")) |i| : (end = i) {
        if (hermesCall(t[i + "<tool_call>".len ..], tries == 0)) |c| return c;
        tries += 1;
        if (tries == 4 or !std.mem.endsWith(u8, t, "</tool_call>")) break;
    }
    // Mistral v11 (Devstral): [TOOL_CALLS]NAME[ARGS]{...} that ends the reply
    if (std.mem.lastIndexOf(u8, t, "[TOOL_CALLS]")) |i| {
        const rest = t[i + "[TOOL_CALLS]".len ..];
        if (std.mem.indexOf(u8, rest, "[ARGS]")) |a| {
            const obj = std.mem.trimStart(u8, rest[a + "[ARGS]".len ..], ws);
            const name = std.mem.trim(u8, rest[0..a], " \t");
            if (ident(name) and obj.len > 0 and obj[0] == '{') if (valueEnd(obj, 0)) |e| if (e == obj.len)
                return .{ .format = "tool_calls+args", .name = name };
        }
    }
    if (std.mem.endsWith(u8, t, "</function>")) {
        // the block that ends the reply: the first <function= after the </function> before the last
        // (text may come right before it on its line; a parameter's value may name another function)
        const prev = std.mem.lastIndexOf(u8, t[0 .. t.len - "</function>".len], "</function>");
        const from = if (prev) |p| p + "</function>".len else 0;
        if (std.mem.indexOfPos(u8, t, from, "<function=")) |i| if (coderCall(t[i..], "function")) |c| return c;
        // a parameter's value held a </function> itself: the last <function= that starts a line, when its
        // block ends as a call's does (its last parameter closed right before the final </function>)
        const inner = std.mem.trimEnd(u8, t[0 .. t.len - "</function>".len], " \t\r\n");
        // (and only when the </function> before it sits inside an open parameter: not prose after an example)
        if (std.mem.endsWith(u8, inner, "</parameter>") and (prev == null or inOpen(t[0..prev.?]))) {
            var at = t.len;
            while (std.mem.lastIndexOf(u8, t[0..at], "<function=")) |i| : (at = i) {
                const before = std.mem.trimEnd(u8, t[0..i], " \t");
                // only the last one that starts a line: an earlier one is in a value or an example
                if (before.len == 0 or before[before.len - 1] == '\n' or std.mem.endsWith(u8, before, "<tool_call>")) return coderCall(t[i..], "function");
            }
        }
        return null;
    }
    // JSON: an object, or an array of them, alone on its lines that ends the reply, in a code fence or not
    var j = t;
    if (std.mem.endsWith(u8, j, "```")) j = std.mem.trimEnd(u8, j[0 .. j.len - 3], ws);
    if (j.len == 0 or (j[j.len - 1] != '}' and j[j.len - 1] != ']')) return null;
    // the lines from the last, each one's first non-blank byte: one pass back over the text
    var line_end = j.len;
    while (true) {
        const ls = if (std.mem.lastIndexOfScalar(u8, j[0..line_end], '\n')) |nl| nl + 1 else 0;
        var i = ls;
        while (i < line_end and (j[i] == ' ' or j[i] == '\t')) i += 1;
        // after a tag, spaces and tabs only: the line ends at line_end
        if (std.mem.startsWith(u8, j[i..line_end], "[TOOL_CALLS]")) i = skipBlank(j[0..line_end], i + "[TOOL_CALLS]".len);
        if (std.mem.startsWith(u8, j[i..line_end], "<|python_tag|>")) i = skipBlank(j[0..line_end], i + "<|python_tag|>".len); // Llama 3
        if (i < line_end and (j[i] == '{' or j[i] == '[')) {
            if (valueEnd(j, i)) |e| if (e == j.len) return jsonCall(j[i..]);
        }
        if (ls == 0) return null;
        line_end = ls - 1;
    }
}

/// The call in what follows a `<tool_call>` opener. `last`: the reply's last opener, where a block cut
/// short (no closing tag) still counts; an earlier one must be closed, at the end of the reply, and its
/// whole body must be the call (the tags inside an argument's value are part of it).
fn hermesCall(after: []const u8, last: bool) ?TextCall {
    const ws = " \t\r\n";
    var body = after;
    const closed = std.mem.endsWith(u8, body, "</tool_call>");
    if (closed) body = body[0 .. body.len - "</tool_call>".len] else if (!last or std.mem.indexOf(u8, body, "</tool_call>") != null) return null; // text after the call
    body = std.mem.trim(u8, body, ws);
    // an earlier opener: an example's own closing tag inside the body, outside an argument's value, means
    // it is prose, not one call (inside a value it is part of the call)
    if (!last and body.len > 0 and body[0] != '{') {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, body, from, "</tool_call>")) |c| : (from = c + 1) if (!inOpen(body[0..c])) return null;
    }
    if (std.mem.startsWith(u8, body, "<function=")) {
        if (!std.mem.endsWith(u8, body, "</function>") and !(last and !closed)) return null;
        return coderCall(body, "tool_call+function");
    }
    if (body.len > 0 and body[0] == '{') {
        // the object must be the whole body (or, last and unclosed, be cut short): not `{...} and more prose`
        if (valueEnd(body, 0)) |e| {
            if (e != body.len) return null;
        } else if (closed or !last) return null;
        if (callName(body, false, 0)) |n| return .{ .format = "tool_call", .name = n };
        return null;
    }
    // GLM: the name, then <arg_key>/<arg_value> pairs (or nothing)
    if (!closed) return null;
    var k: usize = 0;
    while (k < body.len and (std.ascii.isAlphanumeric(body[k]) or body[k] == '_' or body[k] == '-' or body[k] == '.')) k += 1;
    const rest = std.mem.trimStart(u8, body[k..], ws);
    if (!ident(body[0..k])) return null;
    if (rest.len == 0 or (std.mem.startsWith(u8, rest, "<arg_key>") and std.mem.endsWith(u8, rest, "</arg_value>"))) return .{ .format = "tool_call+glm", .name = body[0..k] };
    return null;
}

/// A JSON object that calls a tool, or an array whose last element does.
fn jsonCall(v: []const u8) ?TextCall {
    if (v[0] == '{') return if (callName(v, true, 0)) |n| .{ .format = "json", .name = n } else null;
    // an array: its last element
    var i: usize = 1;
    var last: ?[]const u8 = null;
    while (true) {
        i = skipWs(v, i);
        if (i >= v.len or v[i] == ']') break;
        const e = valueEnd(v, i) orelse return null;
        last = v[i..e];
        i = skipWs(v, e);
        if (i < v.len and v[i] == ',') i += 1;
    }
    const l = last orelse return null;
    if (l.len == 0 or l[0] != '{') return null;
    return if (callName(l, true, 0)) |n| .{ .format = "json", .name = n } else null;
}

/// `<function=NAME>` at the start of `s`: its NAME, when it is a plain identifier.
fn coderCall(s: []const u8, format: []const u8) ?TextCall {
    const rest = s["<function=".len..];
    const end = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
    const name = std.mem.trim(u8, rest[0..end], " ");
    if (!ident(name)) return null;
    return .{ .format = format, .name = name };
}

/// The tool a JSON object's text calls: its top-level "name" (or, OpenAI-shaped, the one in a top-level
/// "function" object, one level only), when that is a plain identifier. `need_args`: "arguments" or "parameters" must be
/// there too. A tool schema is no call: a "description" next to the name, or parameters with
/// "properties" or "type": "object".
fn callName(obj: []const u8, need_args: bool, depth: u8) ?[]const u8 {
    if (field(obj, "name") == null) {
        if (depth > 0) return null; // one level, as the OpenAI shape has
        if (field(obj, "function")) |f| if (f.len > 0 and f[0] == '{') return callName(f, need_args, depth + 1);
    }
    const nv = field(obj, "name") orelse return null;
    if (nv.len < 2 or nv[0] != '"' or nv[nv.len - 1] != '"') return null;
    const name = nv[1 .. nv.len - 1];
    if (!ident(name)) return null;
    if (field(obj, "description") != null) return null;
    const args = field(obj, "arguments") orelse field(obj, "parameters");
    if (need_args and args == null) return null;
    if (field(obj, "parameters")) |p| if (p.len > 0 and p[0] == '{') {
        if (field(p, "properties") != null) return null;
        if (field(p, "type")) |ty| if (std.mem.eql(u8, ty, "\"object\"")) return null;
    };
    return name;
}

/// The raw text of `want`'s value at the top level of the JSON object `obj` (which starts with `{`), or
/// null when it is not there or the object cannot be read that far.
fn field(obj: []const u8, want: []const u8) ?[]const u8 {
    if (obj.len == 0 or obj[0] != '{') return null;
    var i: usize = 1;
    while (true) {
        i = skipWs(obj, i);
        if (i >= obj.len or obj[i] != '"') return null; // `}` ends it; anything else is not a key
        const ke = valueEnd(obj, i) orelse return null;
        const k = obj[i + 1 .. ke - 1];
        i = skipWs(obj, ke);
        if (i >= obj.len or obj[i] != ':') return null;
        i = skipWs(obj, i + 1);
        const ve = valueEnd(obj, i) orelse return null;
        if (std.mem.eql(u8, k, want)) return obj[i..ve];
        i = skipWs(obj, ve);
        if (i >= obj.len or obj[i] != ',') return null;
        i += 1;
    }
}

/// Whether `s` ends inside an argument's value: a GLM `<arg_value>` or a Qwen3-Coder `<parameter=` opened
/// after the last one closed.
fn inOpen(s: []const u8) bool {
    const pairs = [_][2][]const u8{ .{ "<arg_value>", "</arg_value>" }, .{ "<parameter=", "</parameter>" } };
    for (pairs) |pr| if (std.mem.lastIndexOf(u8, s, pr[0])) |o| {
        if (std.mem.lastIndexOf(u8, s, pr[1])) |c| {
            if (o > c) return true;
        } else return true;
    };
    return false;
}

fn skipBlank(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
    return i;
}

fn skipWs(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n' or s[i] == '\r')) i += 1;
    return i;
}

/// Where the JSON value starting at `s[i]` ends (one past its last byte): a string with its escapes,
/// an object or array with what is inside (strings in them skipped), or a bare word. Null when it does
/// not end in `s` (cut short) or `i` is past the end.
fn valueEnd(s: []const u8, i: usize) ?usize {
    if (i >= s.len) return null;
    switch (s[i]) {
        '"' => {
            var k = i + 1;
            while (k < s.len) : (k += 1) switch (s[k]) {
                '\\' => k += 1,
                '"' => return k + 1,
                else => {},
            };
            return null;
        },
        '{', '[' => {
            var depth: usize = 0;
            var k = i;
            while (k < s.len) : (k += 1) switch (s[k]) {
                '"' => k = (valueEnd(s, k) orelse return null) - 1,
                '{', '[' => depth += 1,
                '}', ']' => {
                    depth -= 1;
                    if (depth == 0) return k + 1;
                },
                else => {},
            };
            return null;
        },
        else => {
            var k = i;
            while (k < s.len and std.mem.indexOfScalar(u8, ",}] \t\r\n", s[k]) == null) k += 1;
            return if (k == i) null else k;
        },
    }
}

fn ident(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}

test "textToolCall: a call written into the text that ends the reply" {
    const T = struct {
        fn name(text: []const u8) ?[]const u8 {
            return if (textToolCall(text)) |c| c.name else null;
        }
        fn format(text: []const u8) []const u8 {
            return if (textToolCall(text)) |c| c.format else "";
        }
    };
    const x = std.testing;
    // Hermes / Qwen
    try x.expectEqualStrings("bash", T.name("Let me run the tests.\n<tool_call>\n{\"name\": \"bash\", \"arguments\": {\"command\": \"make\"}}\n</tool_call>\n").?);
    try x.expectEqualStrings("tool_call", T.format("<tool_call>{\"name\":\"read\",\"arguments\":{\"path\":\"a\"}}</tool_call>"));
    try x.expectEqualStrings("read", T.name("<tool_call>{\"name\": \"read\", \"arguments\": {\"path\": \"a\"").?); // cut short: still the end of the reply
    try x.expectEqualStrings("read", T.name("<tool_call>\n{\"name\": \"read\", \"arguments\": {}}").?); // no closing tag, the object ends the reply
    try x.expectEqualStrings("edit", T.name("<tool_call>\n{\"name\": \"read\"}\n</tool_call>\n<tool_call>\n{\"name\": \"edit\"}\n</tool_call>").?); // the last one
    try x.expectEqualStrings("bash", T.name("<tool_call>\n{\"type\": \"function\", \"function\": {\"name\": \"bash\", \"arguments\": {}}}\n</tool_call>").?); // OpenAI-shaped
    // Qwen3-Coder, with and without <tool_call> around it
    try x.expectEqualStrings("bash", T.name("I will check.\n<function=bash>\n<parameter=command>\nls\n</parameter>\n</function>").?);
    try x.expectEqualStrings("function", T.format("<function=bash>\n<parameter=command>\nls\n</parameter>\n</function>"));
    try x.expectEqualStrings("write", T.name("<tool_call>\n<function=write>\n<parameter=path>\na.txt\n</parameter>\n</function>\n</tool_call>").?);
    try x.expectEqualStrings("tool_call+function", T.format("<tool_call>\n<function=write>\n</function>\n</tool_call>"));
    try x.expectEqualStrings("write", T.name("<function=write>\n<parameter=content>\nsee <function=foo> in the docs\n</parameter>\n</function>").?); // a value naming another
    try x.expectEqualStrings("bash", T.name("Mentions <tool_call> tags.\n<function=bash>\n<parameter=command>\nls\n</parameter>\n</function>").?);
    // a bare JSON object on its own lines, in a code fence too
    try x.expectEqualStrings("bash", T.name("Running it now.\n{\"name\": \"bash\", \"arguments\": {\"command\": \"pytest\"}}").?);
    try x.expectEqualStrings("json", T.format("```json\n{\n  \"name\": \"read\",\n  \"parameters\": {\"path\": \"x\"}\n}\n```\n"));
    try x.expectEqualStrings("read", T.name("{\"name\": \"bash\", \"arguments\": {}}\n{\"name\": \"read\", \"arguments\": {\"path\": \"a\"}}").?); // the last line
    try x.expectEqualStrings("bash", T.name("{\"name\": \"bash\", \"arguments\": {\"command\": \"echo '}'\"}}").?); // a brace in a string
    // GLM, Mistral's [TOOL_CALLS], a bare array, a call before </think>, <function= after text on its line
    try x.expectEqualStrings("bash", T.name("<tool_call>bash\n<arg_key>command</arg_key>\n<arg_value>ls</arg_value>\n</tool_call>").?);
    try x.expectEqualStrings("tool_call+glm", T.format("<tool_call>read\n<arg_key>path</arg_key>\n<arg_value>a</arg_value>\n</tool_call>"));
    try x.expectEqualStrings("bash", T.name("[TOOL_CALLS][{\"name\": \"bash\", \"arguments\": {\"command\": \"ls\"}}]").?);
    try x.expectEqualStrings("read", T.name("Checking.\n[{\"name\": \"bash\", \"arguments\": {}}, {\"name\": \"read\", \"arguments\": {\"path\": \"a\"}}]").?);
    try x.expectEqualStrings("bash", T.name("<think>plan\n<tool_call>\n{\"name\": \"bash\", \"arguments\": {}}\n</tool_call>\n</think>").?);
    try x.expectEqualStrings("bash", T.name("Let me check.<function=bash>\n<parameter=command>\nls\n</parameter>\n</function>").?);
    try x.expectEqualStrings("write", T.name("<function=write>\n<parameter=content>\n<function=foo>\n</parameter>\n</function>").?); // a line in a value naming another
    // an argument's value that holds the format's own tags; Mistral v11; Llama 3
    try x.expectEqualStrings("write", T.name("<tool_call>{\"name\":\"write\",\"arguments\":{\"content\":\"<tool_call>x</tool_call>\"}}</tool_call>").?);
    try x.expectEqualStrings("write", T.name("<tool_call>\n<function=write>\n<parameter=content>\nfoo <tool_call> bar\n</parameter>\n</function>\n</tool_call>").?);
    try x.expectEqualStrings("bash", T.name("<tool_call>bash\n<arg_key>command</arg_key>\n<arg_value>see <tool_call> here</arg_value>\n</tool_call>").?);
    try x.expectEqualStrings("write", T.name("<function=write>\n<parameter=content>\na </function> b\n</parameter>\n</function>").?);
    try x.expectEqualStrings("bash", T.name("[TOOL_CALLS]bash[ARGS]{\"command\": \"ls\"}").?);
    try x.expectEqualStrings("bash", T.name("<|python_tag|>{\"name\": \"bash\", \"parameters\": {\"command\": \"ls\"}}").?);
    try x.expect(T.name("<tool_call>{\"name\": \"bash\"}</tool_call> was the old format.\n<tool_call>not a call</tool_call>") == null); // an example, prose, then a tag
    try x.expect(T.name("GLM writes <tool_call>bash<arg_key>command</arg_key><arg_value>ls</arg_value></tool_call> and the value closes it. A placeholder: <tool_call>NAME ... </arg_value></tool_call>") == null);
    try x.expect(T.name("Example: <tool_call><function=bash><parameter=command>ls</parameter></function></tool_call>. The template is <tool_call><function={name}>...</function></tool_call>") == null);
    try x.expect(T.name("Here is the format:\n<function=bash>\n<parameter=command>\nls\n</parameter>\n</function>\n\nAll tests pass; the block closes with </function>") == null);
    try x.expect(T.name("<function=bash>\n<parameter=command>\nls\n</parameter>\n</function>\nand the placeholder form is:\n<function={name}>...</function>") == null);
    try x.expectEqualStrings("bash", T.name("[TOOL_CALLS] bash[ARGS]{\"command\": \"ls\"}").?);
    try x.expectEqualStrings("write", T.name("<tool_call>write\n<arg_key>content</arg_key>\n<arg_value>see <tool_call>x</tool_call> here</arg_value>\n</tool_call>").?);
    try x.expectEqualStrings("write", T.name("<tool_call>\n<function=write>\n<parameter=content>\nfoo <tool_call>x</tool_call> bar\n</parameter>\n</function>\n</tool_call>").?);
    try x.expect(T.name("Here is the format:\n<function=bash>\n<parameter=command>\nls\n</parameter>\n</function>\n\nIt closes with </parameter></function>") == null);
    try x.expect(T.name("<function=bash>\n<parameter=command>\nls\n</parameter>\n</function>\nNote the order:\n</parameter>\n</function>") == null);
    // not calls
    try x.expect(T.name("<tool_call>{\"name\": \"bash\"}</tool_call>\nThat is the format awl expects.") == null); // prose after
    try x.expect(T.name("awl reads <tool_call>{\"name\": \"bash\"} blocks now. All tests pass.") == null);
    try x.expect(T.name("Example:\n```\n<tool_call>{\"name\":\"bash\",\"arguments\":{\"command\":\"rm -rf build\"}}</tool_call>\n```") == null); // fenced example
    try x.expect(T.name("The result is:\n{\"name\": \"Ada\", \"age\": 36}") == null); // no arguments
    try x.expect(T.name("Call it like {\"name\": \"bash\", \"arguments\": {}}") == null); // inside a sentence
    try x.expect(T.name("{\"name\": \"bash\", \"arguments\": {}}\nand then the tests pass\n{\"ok\": true}") == null); // the last object is not a call
    try x.expect(T.name("{\"name\":\"read\",\"description\":\"Read a file\",\"parameters\":{\"type\":\"object\",\"properties\":{}}}") == null); // a schema
    try x.expect(T.name("{\"name\":\"read\",\"parameters\":{\"type\":\"object\"}}") == null); // a schema without its description
    try x.expect(T.name("{\"model\": \"m\", \"tools\": [{\"type\": \"function\", \"function\": {\"name\": \"bash\", \"parameters\": {}}}]}") == null); // a request body
    try x.expect(T.name("{\"users\": [{\"name\": \"agent\"}], \"arguments\": 3}") == null); // name not at the top level
    try x.expect(T.name("type Call struct {\n\tArgs string `json:\"arguments\"`\n}") == null);
    try x.expect(T.name("[1, 2, 3]") == null);
    try x.expect(T.name("Results:\n[{\"name\": \"Ada\"}, {\"name\": \"Bo\"}]") == null);
    try x.expect(T.name("<tool_call>bash and more words</tool_call>") == null);
    try x.expect(T.name("{\"function\": {\"function\": {\"name\": \"bash\", \"arguments\": {}}}}") == null); // one level only
    try x.expect(T.name("All 12 tests pass. Changed: src/a.py") == null);
    try x.expect(T.name("") == null);
    try x.expect(T.name("<tool_call>{\"name\": \"rm -rf /\"}</tool_call>") == null); // not an identifier
    try x.expect(T.name("Use <function=bash> tags.") == null);
    // odd and short inputs never read past the end
    for ([_][]const u8{ "<tool_call>", "<function=", "<function=</function>", "</function>", "{\"name\"", "{\"name\":", "}", "]", "[", "```", "<tool_call></tool_call>", "{\"name\":\"a\",", "{\"a\":\"\\", "{\"name\":\"bash\",\"arguments\":[}", "[TOOL_CALLS]", "[TOOL_CALLS]]", "[,]", "\n}", "</think>", "[TOOL_CALLS]\nfoo}", "<|python_tag|>\n}", "[TOOL_CALLS] \n]", "[TOOL_CALLS]<|python_tag|>\n}", "[TOOL_CALLS][ARGS]{}" }) |s| _ = textToolCall(s);
}

test "parseModels: whether a model takes images, when the listing says" {
    var ids = Buf.init(1 << 16);
    defer ids.free();
    var out: [4]ModelInfo = undefined;
    // llama.cpp: a "models" list beside "data", with capabilities
    var l = try parseModels("{\"models\":[{\"name\":\"q.gguf\",\"model\":\"q.gguf\",\"capabilities\":[\"completion\"]}],\"data\":[{\"id\":\"q\"}]}", &ids, &out);
    try std.testing.expectEqual(@as(?bool, false), l[0].vision);
    l = try parseModels("{\"models\":[{\"name\":\"q\",\"capabilities\":[\"completion\",\"multimodal\"]}],\"data\":[{\"id\":\"q\"}]}", &ids, &out);
    try std.testing.expectEqual(@as(?bool, true), l[0].vision);
    // OpenRouter: architecture.input_modalities
    l = try parseModels("{\"data\":[{\"id\":\"a\",\"architecture\":{\"input_modalities\":[\"text\",\"image\"]}},{\"id\":\"b\",\"architecture\":{\"input_modalities\":[\"text\"]}}]}", &ids, &out);
    try std.testing.expectEqual(@as(?bool, true), l[0].vision);
    try std.testing.expectEqual(@as(?bool, false), l[1].vision);
    // most servers: id, object, owned_by
    l = try parseModels("{\"data\":[{\"id\":\"qwen4_fast\",\"object\":\"model\",\"owned_by\":\"x\"}]}", &ids, &out);
    try std.testing.expectEqual(@as(?bool, null), l[0].vision);
    // another shape: the models are still listed, vision unknown
    l = try parseModels("{\"data\":[{\"id\":\"a\",\"architecture\":\"llama\"}],\"models\":null}", &ids, &out);
    try std.testing.expectEqualStrings("a", l[0].id);
    try std.testing.expectEqual(@as(?bool, null), l[0].vision);
    l = try parseModels("{\"models\":[{\"name\":\"q\",\"capabilities\":[1,2]}],\"data\":[{\"id\":\"q\"}]}", &ids, &out);
    try std.testing.expectEqual(@as(?bool, null), l[0].vision);
    try std.testing.expectError(error.Server, parseModels("{\"models\":[{\"name\":\"q\",\"capabilities\":[\"a\"}],\"data\":[{\"id\":\"q\"}]}", &ids, &out));
    try std.testing.expectError(error.Server, parseModels("{\"models\":[{\"name\":\"q\",\"capabilities\":[}],\"data\":[{\"id\":\"q\"}]}", &ids, &out));
    try std.testing.expectError(error.Server, parseModels("{\"models\":[{\"name\":\"q\",\"capabilities\":[\"a\"", &ids, &out));
}

/// The plan's quota, credit or usage limit is spent, read from the error's code or type as a JSON string
/// (OpenAI's insufficient_quota, Codex's usage_limit_reached, Anthropic's credit_balance_exhausted,
/// OpenCode Zen's Go/FreeUsageLimitError), never from the message: a per-minute throttle's message names
/// billing and quotas too. It resets in hours or on payment, so a retry only spends the user's time.
fn quotaGone(body: []const u8) bool {
    for ([_][]const u8{ "\"insufficient_quota\"", "\"usage_limit_reached\"", "\"credit_balance_exhausted\"", "\"organization_usage_limit_exceeded\"", "\"usage_not_included\"", "UsageLimitError\"" }) |k|
        if (std.mem.indexOf(u8, body, k) != null) return true;
    return false;
}

test "a spent quota is told from a rate limit by its code" {
    try std.testing.expect(quotaGone(
        \\HTTP 429: {"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota","code":"insufficient_quota"}}
    ));
    try std.testing.expect(quotaGone(
        \\{"type":"error","error":{"type":"FreeUsageLimitError"}}
    ));
    try std.testing.expect(quotaGone(
        \\{"error":{"code":"organization_usage_limit_exceeded"}}
    ));
    try std.testing.expect(quotaGone(
        \\{"error":{"code":"usage_not_included"}}
    ));
    // throttles that are waited out: their messages name quotas and billing, their codes do not
    try std.testing.expect(!quotaGone("HTTP 429: You exceeded your current quota, please check your plan and billing details. Please retry in 33.5s."));
    try std.testing.expect(!quotaGone(
        \\{"error":{"message":"Rate limit reached on requests per min. Please try again in 20s. Visit https://platform.openai.com/account/billing.","type":"requests","code":"rate_limit_exceeded"}}
    ));
    try std.testing.expect(!quotaGone("HTTP 429: code: insufficient_quota, as a word in the message"));
}

/// The wait an error's text names when no header does: OpenAI's "Please try again in 1.5s" / "in 20ms" /
/// "in 1m30s", Gemini's "Please retry in 33.5s". Null when the text names none.
fn hintMs(text: []const u8) ?u64 {
    for ([_][]const u8{ "try again in ", "retry in " }) |k| {
        const at = std.ascii.indexOfIgnoreCase(text, k) orelse continue;
        var i = at + k.len;
        var ms: u64 = 0;
        var parts: u32 = 0;
        while (true) : (parts += 1) { // number and unit, repeated: 1h2m3.5s
            const n0 = i;
            while (i < text.len and (std.ascii.isDigit(text[i]) or text[i] == '.')) i += 1;
            if (i == n0 or i == text.len) break;
            const unit: u64 = if (std.mem.startsWith(u8, text[i..], "ms")) 1 else switch (text[i]) {
                's' => 1000,
                'm' => 60_000,
                'h' => 3_600_000,
                else => break,
            };
            ms +|= http.Response.waitMs(text[n0..i], unit) orelse break;
            i += if (unit == 1) 2 else 1;
        }
        if (parts > 0) return ms;
    }
    return null;
}

test "the wait an error's text names" {
    const cases = [_]struct { s: []const u8, ms: ?u64 }{
        .{ .s = "Rate limit reached for gpt-4o. Please try again in 1.5s. Visit", .ms = 1500 },
        .{ .s = "Please try again in 20ms.", .ms = 20 },
        .{ .s = "please try again in 1m30s", .ms = 90_000 },
        .{ .s = "You exceeded your current quota. Please retry in 33.5s.", .ms = 33_500 },
        .{ .s = "try again in 2h", .ms = 7_200_000 },
        .{ .s = "Please try again in a moment.", .ms = null },
        .{ .s = "try again in 5 minutes", .ms = null }, // no unit right after the number
        .{ .s = "overloaded", .ms = null },
    };
    for (cases) |c| try std.testing.expectEqual(c.ms, hintMs(c.s));
}

test "a reply is whole with a finish_reason, or with its usage alone at the end; usage before any text says nothing" {
    ui.quiet = true;
    const usage = "{\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}";
    const text = "{\"choices\":[{\"delta\":{\"content\":\"he\"},\"finish_reason\":null}],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":1}}";
    var t = Turn{};
    for ([_][]const u8{ usage, text }) |e| try event(e, &t);
    try std.testing.expect(!t.whole);
    try event(usage, &t);
    try std.testing.expect(t.whole);
    const call = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"n\",\"arguments\":\"{\"}}]}}]}";
    for ([_][]const u8{ text, call }) |more| {
        try event(more, &t);
        try std.testing.expect(!t.whole);
        try event(usage, &t);
        try std.testing.expect(t.whole);
    }
    t.reset();
    try std.testing.expect(!t.whole);
    for ([_][]const u8{ "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}", usage, "{\"choices\":[{\"delta\":{}}]}" }) |e| {
        try event(e, &t);
        try std.testing.expect(t.whole);
    }
}

test "event accumulates content and split tool calls" {
    var t = Turn{};
    ui.quiet = true;
    try event("{\"choices\":[{\"delta\":{\"content\":\"he\"}}]}", &t);
    try event("{\"choices\":[{\"delta\":{\"content\":\"llo \\u00e9\"}}]}", &t);
    try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"pa\"}}]}}]}", &t);
    try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":\\\"a\\\"}\"}}]}}]}", &t);
    try event("{\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}", &t);
    try std.testing.expectEqualStrings("hello é", t.content.items());
    try std.testing.expectEqual(@as(usize, 1), t.n);
    // no index: a new id opens the next call, deltas without one continue the last
    try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c2\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"co\"}}]}}]}", &t);
    try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"mmand\\\":\\\"ls\\\"}\"}}]}}]}", &t);
    try std.testing.expectEqual(@as(usize, 2), t.n);
    try std.testing.expectEqualStrings("bash", t.calls[1].name.get());
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", t.calls[1].args.items());
    try std.testing.expectEqualStrings("{\"path\":\"a\"}", t.calls[0].args.items());
    try std.testing.expectEqualStrings("c1", t.calls[0].id.get());
    try std.testing.expectEqualStrings("read", t.calls[0].name.get());
    try std.testing.expectEqualStrings("{\"path\":\"a\"}", t.calls[0].args.items());
    try std.testing.expectEqual(@as(u64, 7), t.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 0), t.cached_tokens);
    try event("{\"choices\":[],\"usage\":{\"prompt_tokens\":90,\"completion_tokens\":4,\"prompt_tokens_details\":{\"cached_tokens\":64}}}", &t);
    try std.testing.expectEqual(@as(u64, 64), t.cached_tokens);
    try event("{\"choices\":[],\"usage\":{\"prompt_tokens\":90,\"completion_tokens\":4,\"prompt_tokens_details\":null,\"prompt_cache_hit_tokens\":80}}", &t);
    try std.testing.expectEqual(@as(u64, 80), t.cached_tokens);
    // no count overflows the sums made of it
    try event("{\"choices\":[],\"usage\":{\"prompt_tokens\":18446744073709551615,\"completion_tokens\":9223372036854775808,\"completion_tokens_details\":{\"reasoning_tokens\":18446744073709551615},\"prompt_tokens_details\":{\"cached_tokens\":18446744073709551615}}}", &t);
    for ([_]u64{ t.prompt_tokens, t.completion_tokens, t.reasoning_tokens, t.cached_tokens }) |n| try std.testing.expectEqual(@as(u64, 4294967295), n);
    t.reasoning_tokens = 0;
    // Gemini: whole calls without an index, ids empty, the signature on the first one
    try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"},\"extra_content\":{\"google\":{\"thought_signature\":\"c2ln\"}}},{\"id\":\"\",\"function\":{\"name\":\"grep\",\"arguments\":\"{}\"}}]}}]}", &t);
    try std.testing.expectEqual(@as(usize, 4), t.n);
    try std.testing.expectEqualStrings("read", t.calls[2].name.get());
    try std.testing.expectEqualStrings("c2ln", t.calls[2].sig.items());
    try std.testing.expectEqualStrings("grep", t.calls[3].name.get());
    try std.testing.expectEqual(@as(usize, 0), t.calls[3].sig.len);
    t.reset();
    try std.testing.expectEqual(@as(usize, 0), t.calls[2].sig.len);
    try std.testing.expectEqual(@as(usize, 0), t.n);
}

test "looping: a reply stuck repeating one block is told from repetitive prose, tables, code and logs" {
    var b = Buf.init(1 << 20);
    defer b.free();
    const para = "Wait, the test expects the parser to return null on an empty line. Let me check parse() again: it trims the line, " ++
        "then returns null when nothing is left. So the empty line case is fine. But what about a line of spaces? Same thing. ";
    // a paragraph said over and over after some prose: the block and where its copies start
    b.add("Let me look at the parser first.\n");
    for (0..20) |_| b.add(para);
    var l = looping(b.items()) orelse return error.TestExpectedLoop;
    try std.testing.expectEqual(para.len, l.block);
    try std.testing.expectEqual(@as(usize, 33), l.start);
    // ending mid-copy: the same block, whatever byte the stream stopped on
    b.add(para[0..77]);
    l = looping(b.items()) orelse return error.TestExpectedLoop;
    try std.testing.expectEqual(para.len, l.block);
    // a short sentence said over and over: not yet at 4 KB (its unit is under rep_block, as a table's row is),
    // a loop past 16 KB, as a block of its copies of 200 bytes or more
    b.reset();
    while (b.len < rep_span + 100) b.add("I will run the tests now. ");
    try std.testing.expect(looping(b.items()) == null);
    while (b.len < rep_span_short + 100) b.add("I will run the tests now. ");
    l = looping(b.items()) orelse return error.TestExpectedLoop;
    try std.testing.expect(l.block >= rep_block and l.block % 26 == 0 and l.start == 0);
    // not a loop under 16 KB: a JSON array of one object, a row of dashes, a blank grid (an answer's fixture or art)
    b.reset();
    b.add("[");
    while (b.len < 6000) b.add("{\"id\": 0, \"name\": \"\", \"tags\": [], \"ok\": true}, ");
    try std.testing.expect(looping(b.items()) == null);
    b.reset();
    while (b.len < 5000) b.add("-");
    try std.testing.expect(looping(b.items()) == null);
    b.reset();
    while (b.len < 4400) b.add("|" ++ " " ** 70 ++ "|\n");
    try std.testing.expect(looping(b.items()) == null);
    // a 2 KB passage four times
    b.reset();
    var big = Buf.init(4096);
    defer big.free();
    for (0..2000) |i| big.byte(@intCast('a' + (i * 7 + i / 13) % 26));
    b.add("start ");
    for (0..4) |_| b.add(big.items());
    l = looping(b.items()) orelse return error.TestExpectedLoop;
    try std.testing.expectEqual(@as(usize, 2000), l.block);
    // not a loop: the same passage three times (a log's error block printed three times)
    b.truncate(6 + 3 * 2000);
    try std.testing.expect(looping(b.items()) == null);
    b.reset();
    for (0..3) |_| b.add(para);
    try std.testing.expect(looping(b.items()) == null);
    // not a loop: one log line said many times, under 4 KB (a quoted log, a zero-filled array)
    b.reset();
    while (b.len < rep_span - 64) b.add("PASS tests/unit/test_parser.py::test_empty_line\n");
    try std.testing.expect(looping(b.items()) == null);
    b.reset();
    while (b.len < rep_span - 64) b.add("    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,\n");
    try std.testing.expect(looping(b.items()) == null);
    // not a loop: a long table and code whose lines differ in a number
    b.reset();
    b.add("| step | file | lines |\n|---|---|---|\n");
    for (0..400) |i| b.print("| {d} | src/module_{d}.zig | 120 |\n", .{ i, i % 7 });
    try std.testing.expect(looping(b.items()) == null);
    b.reset();
    for (0..400) |i| b.print("        case {d}: return table[{d}] + offset; // same shape\n", .{ i, i });
    try std.testing.expect(looping(b.items()) == null);
    // not a loop: copies, then the reply moved on
    b.reset();
    for (0..20) |_| b.add(para);
    b.add("\nThe empty line case is handled. Next, the parser's error path for an unterminated string.");
    try std.testing.expect(looping(b.items()) == null);
    // not a loop: text with no repeats at all
    b.reset();
    var x: u32 = 1;
    while (b.len < 20000) {
        x = x *% 1103515245 +% 12345;
        b.byte(@intCast('a' + (x >> 16) % 26));
        if (x % 7 == 0) b.byte(' ');
    }
    try std.testing.expect(looping(b.items()) == null);
}

test "a looping stream stops: reasoning or text cut after the first copy; not with a call started, nor with AWL_REPEAT=off" {
    ui.quiet = true;
    const para = "Hmm, but the caller passes the length in bytes, not characters. So the cut lands mid-character when the text has é or ✓ in it. " ++
        "Let me re-read the function to make sure the length really is in bytes and not in code points. ";
    var ev = Buf.init(4096);
    defer ev.free();
    inline for (.{ "reasoning_content", "content" }) |key_| {
        var t = Turn{};
        try event("{\"choices\":[{\"delta\":{\"" ++ key_ ++ "\":\"First, the plan. \"}}]}", &t);
        var copies: usize = 0;
        while (t.repeat == .none and copies < 100) : (copies += 1) {
            ev.reset();
            ev.add("{\"choices\":[{\"delta\":{\"" ++ key_ ++ "\":\"" ++ para ++ "\"}}]}");
            try event(ev.items(), &t);
        }
        const b = if (comptime std.mem.eql(u8, key_, "content")) &t.content else &t.reasoning;
        try std.testing.expectEqual(if (comptime std.mem.eql(u8, key_, "content")) Where.content else Where.reasoning, t.repeat);
        try std.testing.expectEqual(para.len, t.repeat_block);
        try std.testing.expect(copies * para.len < rep_span + rep_every + 2 * para.len); // seen within a look or so of the floor
        try std.testing.expectEqualStrings("First, the plan. " ++ para, b.items());
        t.reset();
        try std.testing.expectEqual(Where.none, t.repeat);
    }
    // a block cut mid-character keeps the whole character
    {
        var t = Turn{};
        comptime var blk: []const u8 = "";
        inline for (0..150) |i| blk = blk ++ [_]u8{ 0xC4 + i / 64, 0x80 + i % 64 };
        blk = blk ++ "é";
        try event("{\"choices\":[{\"delta\":{\"content\":\"ĩ\"}}]}", &t);
        while (t.repeat == .none and t.content.len < 64 * 1024) try event("{\"choices\":[{\"delta\":{\"content\":\"" ++ blk ++ "\"}}]}", &t);
        try std.testing.expectEqual(Where.content, t.repeat);
        try std.testing.expectEqualStrings("ĩ" ++ blk, t.content.items());
    }
    // text after a call has started is not looked at; nor anything with AWL_REPEAT=off
    for ([_]bool{ true, false }) |call| {
        var t = Turn{};
        if (call) try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}", &t);
        repeat_on = call;
        defer repeat_on = true;
        for (0..100) |_| try event("{\"choices\":[{\"delta\":{\"content\":\"" ++ para ++ "\",\"reasoning_content\":\"" ++ para ++ "\"}}]}", &t);
        try std.testing.expectEqual(Where.none, t.repeat);
        try std.testing.expectEqual(100 * para.len, t.content.len);
    }
}

test "the first token: a role-only or empty delta is not one; the last token ends before the usage event" {
    var t = Turn{};
    ui.quiet = true;
    try event("{\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}", &t);
    try event("{\"choices\":[{\"delta\":{\"role\":\"assistant\",\"tool_calls\":[]}}]}", &t); // some servers send an empty list
    try event("{\"choices\":[{\"delta\":{\"content\":\"\",\"reasoning_content\":\"\"}}]}", &t);
    try std.testing.expectEqual(@as(u64, 0), t.first_ns);
    try std.testing.expectEqual(@as(u64, 0), t.last_ns);
    try event("{\"choices\":[{\"delta\":{\"reasoning_content\":\"hm\"}}]}", &t);
    const first = t.first_ns;
    try std.testing.expect(first > 0);
    try event("{\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}", &t);
    try std.testing.expectEqual(first, t.first_ns);
    try std.testing.expect(t.last_ns >= first);
    const last = t.last_ns;
    try event("{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}", &t);
    try event("{\"choices\":[{\"delta\":{\"tool_calls\":[]},\"finish_reason\":\"stop\"}]}", &t);
    try event("{\"choices\":[],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":500,\"completion_tokens_details\":{\"reasoning_tokens\":null}}}", &t); // null: not a failed reply
    try std.testing.expectEqual(@as(u64, 500), t.completion_tokens);
    try event("{\"choices\":[],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":500,\"completion_tokens_details\":{\"reasoning_tokens\":490}}}", &t);
    try std.testing.expectEqual(last, t.last_ns);
    try std.testing.expectEqual(@as(u64, 490), t.reasoning_tokens);
    t.reset();
    try std.testing.expectEqual(@as(u64, 0), t.first_ns + t.last_ns + t.reasoning_tokens);
}

test "a tool call id of any length comes back whole and still names one call" {
    // Kept to 128 bytes, a longer id was not the one received, and each delta that repeated the
    // id without an index opened a new call.
    var t = Turn{};
    ui.quiet = true;
    const id = "call_" ++ "x" ** 300;
    try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"" ++ id ++ "\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"co\"}}]}}]}", &t);
    try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"" ++ id ++ "\",\"function\":{\"arguments\":\"mmand\\\":\\\"ls\\\"}\"}}]}}]}", &t);
    try std.testing.expectEqual(@as(usize, 1), t.n);
    try std.testing.expectEqualStrings(id, t.calls[0].id.get());
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", t.calls[0].args.items());
    t.reset();
    try std.testing.expectEqual(@as(usize, 0), t.calls[0].id.n);
}

/// One streamed tool-call delta, as a server writes it. `fields` is the inside of the call object.
fn delta(t: *Turn, comptime fields: []const u8) Error!void {
    return event("{\"choices\":[{\"delta\":{\"tool_calls\":[{" ++ fields ++ "}]}}]}", t);
}

test "an id or name too long to keep fails the reply; it is not cut" {
    var t = Turn{};
    ui.quiet = true;
    var e = Buf.init(12 << 20);
    defer e.free();
    for ([_]usize{max_id + 1}) |len| {
        for ([_][]const u8{ "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"", "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"" }, [_][]const u8{ "\"}]}}]}", "\"}}]}}]}" }) |head, tail| {
            t.reset();
            e.reset();
            e.add(head);
            @memset(e.extend(len), 'x');
            e.add(tail);
            try std.testing.expectError(error.Server, event(e.items(), &t));
            try std.testing.expect(std.mem.indexOf(u8, detail[0..detail_len], "longer than") != null);
        }
    }
    // the longest that is kept comes back whole
    t.reset();
    e.reset();
    e.add("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"");
    @memset(e.extend(max_id), 'y');
    e.add("\",\"function\":{\"name\":\"bash\"}}]}}]}");
    try event(e.items(), &t);
    try std.testing.expectEqual(max_id, t.calls[0].id.get().len);
    // a name sent in pieces is held to the same length
    t.reset();
    e.reset();
    e.add("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"");
    @memset(e.extend(max_id), 'n');
    e.add("\"}}]}}]}");
    try event(e.items(), &t);
    try std.testing.expectError(error.Server, delta(&t, "\"index\":0,\"function\":{\"name\":\"n\"}"));
    t.reset();
}

test "tool calls: sixteen, a seventeenth, interleaved and sparse indexes, a late or empty id" {
    var t = Turn{};
    ui.quiet = true;
    // sixteen calls are kept; the seventeenth stops the reply
    inline for (0..max_calls) |i| try delta(&t, std.fmt.comptimePrint("\"index\":{d},\"id\":\"c{d}\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{}}\"}}", .{ i, i }));
    try std.testing.expectEqual(@as(usize, max_calls), t.n);
    try std.testing.expect(!t.overflow);
    try std.testing.expectEqualStrings("c15", t.calls[15].id.get());
    try delta(&t, "\"index\":16,\"id\":\"c16\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}");
    try std.testing.expect(t.overflow);
    try std.testing.expectEqual(@as(usize, max_calls), t.n);
    t.reset();
    try std.testing.expectEqual(@as(usize, 0), t.calls[15].id.get().len);
    // deltas of two calls interleaved by index
    try delta(&t, "\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"pa\"}");
    try delta(&t, "\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"co\"}");
    try delta(&t, "\"index\":0,\"function\":{\"arguments\":\"th\\\":1}\"}");
    try delta(&t, "\"index\":1,\"function\":{\"arguments\":\"mmand\\\":2}\"}");
    try std.testing.expectEqual(@as(usize, 2), t.n);
    try std.testing.expectEqualStrings("{\"path\":1}", t.calls[0].args.items());
    try std.testing.expectEqualStrings("{\"command\":2}", t.calls[1].args.items());
    try std.testing.expectEqualStrings("a", t.calls[0].id.get());
    try std.testing.expectEqualStrings("b", t.calls[1].id.get());
    t.reset();
    // with an index, the id may come after the arguments
    try delta(&t, "\"index\":0,\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}");
    try delta(&t, "\"index\":0,\"id\":\"late\"");
    try std.testing.expectEqual(@as(usize, 1), t.n);
    try std.testing.expectEqualStrings("late", t.calls[0].id.get());
    t.reset();
    // and without an index: an id for a call that has a name and no id yet is that call's id
    try delta(&t, "\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}");
    try delta(&t, "\"id\":\"late\"");
    try std.testing.expectEqual(@as(usize, 1), t.n);
    try std.testing.expectEqualStrings("late", t.calls[0].id.get());
    try std.testing.expectEqualStrings("read", t.calls[0].name.get());
    try delta(&t, "\"id\":\"next\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}");
    try std.testing.expectEqual(@as(usize, 2), t.n);
    t.reset();
    // an empty id is no id (agent.zig names the call itself)
    try delta(&t, "\"index\":0,\"id\":\"\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}");
    try std.testing.expectEqual(@as(usize, 0), t.calls[0].id.get().len);
    t.reset();
    // an index past the last call: the calls before it exist, empty
    try delta(&t, "\"index\":5,\"id\":\"f\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}");
    try std.testing.expectEqual(@as(usize, 6), t.n);
    try std.testing.expectEqual(@as(usize, 0), t.calls[0].name.get().len);
    try std.testing.expectEqualStrings("f", t.calls[5].id.get());
    t.reset();
    // an index that is not a count fails the reply
    try std.testing.expectError(error.Server, delta(&t, "\"index\":-1,\"id\":\"f\""));
    try std.testing.expectError(error.Server, delta(&t, "\"index\":99999999999999999999999,\"id\":\"f\""));
    try delta(&t, "\"index\":4000000000,\"id\":\"f\"");
    try std.testing.expect(t.overflow);
    try std.testing.expectEqual(@as(usize, 0), t.n);
    t.reset();
}

test "an id with quotes, a backslash, a newline, a NUL or a non-ASCII letter goes back as the same JSON string" {
    var t = Turn{};
    ui.quiet = true;
    try delta(&t, "\"index\":0,\"id\":\"a\\\"b\\\\c\\nd\\u0000e\\u00e9\\ud83d\\ude00\",\"function\":{\"name\":\"read\"}");
    const id = "a\"b\\c\nd\x00e\u{e9}\u{1F600}";
    try std.testing.expectEqualStrings(id, t.calls[0].id.get());
    var out = Buf.init(4096);
    defer out.free();
    @import("buf.zig").str(&out, t.calls[0].id.get());
    const back = try std.json.parseFromSlice([]const u8, std.testing.allocator, out.items(), .{});
    defer back.deinit();
    try std.testing.expectEqualStrings(id, back.value);
    t.reset();
    // bytes that are not UTF-8 never become an id: the event is refused
    try std.testing.expectError(error.Server, event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\xffb\"}]}}]}", &t));
    try std.testing.expectEqual(@as(usize, 0), t.n);
    t.reset();
}

test "streamed bash loop requires an oversized argument, respects off and resets for reuse" {
    const quiet = ui.quiet;
    defer ui.quiet = quiet;
    ui.quiet = true;
    const original = repeat_on;
    defer repeat_on = original;
    var t = Turn{};
    defer t.calls[0].args.free();
    const prefix = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{";
    const suffix = "}}]}}]}";
    const chunk = "abcXYZ_1234\\\\n" ** 512;
    const limit = 32 * std.heap.pageSize();
    for ([_]bool{ false, true, true }) |enabled| {
        repeat_on = enabled;
        try event(prefix ++ "\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"\"" ++ suffix, &t);
        while (t.repeat == .none and t.calls[0].args.len < limit + limit / 4) {
            try event(prefix ++ "\"arguments\":\"" ++ chunk ++ "\"" ++ suffix, &t);
        }
        try std.testing.expectEqual(if (enabled) Where.bash else Where.none, t.repeat);
        try std.testing.expect(t.calls[0].args.len >= limit);
        t.reset();
        try std.testing.expectEqual(@as(usize, 0), t.calls[0].rep_next);
    }
}

test "a streamed call whose arguments repeat for rep_args bytes stops the reply, whatever the tool; less, or a run that ended, does not" {
    const quiet = ui.quiet;
    defer ui.quiet = quiet;
    ui.quiet = true;
    defer repeat_on = true;
    var t = Turn{};
    defer for (t.calls[0..2]) |*c| c.args.free();
    const H = struct {
        fn args(turn: *Turn, i: usize, s: []const u8) !void {
            var ev = Buf.init(1 << 20);
            defer ev.free();
            ev.print("{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"function\":{{\"arguments\":", .{i});
            @import("buf.zig").str(&ev, s);
            ev.add("}}]}}]}");
            try event(ev.items(), turn);
        }
        /// Two calls: a small one, then `name` with its content still open.
        fn open(turn: *Turn, comptime name: []const u8) !void {
            turn.reset();
            try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"date\\\"}\"}}]}}]}", turn);
            try event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"" ++ name ++ "\",\"arguments\":\"{\\\"path\\\":\\\"x\\\",\\\"content\\\":\\\"\"}}]}}]}", turn);
        }
    };
    const unit = "|foo[0-9]+bar";
    inline for (.{ "write", "edit", "mcp__x__y", "bash" }) |name| { // bash: a loop outside its command
        try H.open(&t, name);
        const from = t.calls[1].args.len;
        while (t.repeat == .none and t.calls[1].args.len < 2 * rep_args) try H.args(&t, 1, unit ** 64);
        try std.testing.expectEqual(Where.args, t.repeat);
        try std.testing.expect(t.repeat_block % unit.len == 0);
        const run = t.calls[1].args.len - from;
        const most: usize = if (comptime std.mem.eql(u8, name, "bash")) rep_span_short else rep_args;
        try std.testing.expect(run >= most and run < most + 2 * rep_span);
    }
    const list = "10,20,30,40,50,60,70,80,90,100,110,120,130,140,150,160,170,180,190,200,210,220,230,240,250,260,270,";
    inline for (.{ "0", "9", list, "\n  " }) |u| {
        try H.open(&t, "bash");
        try H.args(&t, 1, "x = [");
        const from = t.calls[1].args.len;
        while (t.repeat == .none and t.calls[1].args.len < rep_args) try H.args(&t, 1, u);
        try std.testing.expectEqual(Where.args, t.repeat);
        const run = t.calls[1].args.len - from;
        try std.testing.expect(run + 1 >= rep_span_short and run < rep_span_short + rep_span + 2 * u.len);
    }
    inline for (.{ "0", "=", list, "0.0,0.0,0.0\\n" }) |u| {
        try H.open(&t, "bash");
        const rows = comptime std.mem.endsWith(u8, u, "\\n");
        while (t.calls[1].args.len + 2 * u.len < if (rows) 100_000 else rep_span_short) try H.args(&t, 1, u);
        try std.testing.expectEqual(Where.none, t.repeat);
        try H.args(&t, 1, "\"}");
        try std.testing.expectEqual(Where.none, t.repeat);
    }
    try H.open(&t, "bash");
    try H.args(&t, 1, "python");
    while (t.calls[1].args.len < 100_000) try H.args(&t, 1, "0.5,1.5,2.5," ** 17 ++ "\\n");
    try std.testing.expectEqual(Where.none, t.repeat);
    inline for (.{ "0", "x" }) |u| {
        try H.open(&t, "write");
        while (t.calls[1].args.len < 98304) try H.args(&t, 1, u ** 64);
        cutLoop(&t);
        try std.testing.expectEqual(Where.none, t.repeat);
        t.length_cut = true;
        if (comptime std.mem.eql(u8, u, "x")) try H.args(&t, 1, " and the rest of the text");
        cutLoop(&t);
        try std.testing.expectEqual(if (comptime std.mem.eql(u8, u, "0")) Where.args else Where.none, t.repeat);
    }
    // off: never
    repeat_on = false;
    try H.open(&t, "write");
    while (t.calls[1].args.len < 2 * rep_args) try H.args(&t, 1, unit ** 64);
    try std.testing.expectEqual(Where.none, t.repeat);
    repeat_on = true;
    // just under the floor, ending in one-byte deltas: zeros, spaces, an escaped newline, one line of a table
    inline for (.{ "0", " ", "\\n", "AAAA", "0.0,0.0,0.0\\n" }) |u| {
        try H.open(&t, "write");
        while (t.calls[1].args.len + 4096 + u.len * 512 < rep_args) try H.args(&t, 1, u ** 512);
        while (t.calls[1].args.len + 16 * u.len < rep_args) try H.args(&t, 1, u ** 16);
        while (t.calls[1].args.len + u.len < rep_args) try H.args(&t, 1, u);
        try std.testing.expectEqual(Where.none, t.repeat);
        try H.args(&t, 1, "\"}");
        try std.testing.expectEqual(Where.none, t.repeat);
    }
    // well past the floor: long runs with something else between them, and lines that differ in a number
    try H.open(&t, "write");
    for (0..6) |i| {
        for (0..100) |_| try H.args(&t, 1, "0" ** 1024);
        var nb: [32]u8 = undefined;
        try H.args(&t, 1, try std.fmt.bufPrint(&nb, "block {d}\\n", .{i}));
    }
    try std.testing.expect(t.calls[1].args.len > 2 * rep_args);
    try std.testing.expectEqual(Where.none, t.repeat);
    try H.open(&t, "write");
    var row: usize = 0;
    while (t.calls[1].args.len < 2 * rep_args) {
        var nb: [2048]u8 = undefined;
        var n: usize = 0;
        for (0..16) |_| {
            n += (try std.fmt.bufPrint(nb[n..], "    case {d}: return table[{d}] + offset; // same shape\\n", .{ row, row })).len;
            row += 1;
        }
        try H.args(&t, 1, nb[0..n]);
    }
    try std.testing.expectEqual(Where.none, t.repeat);
    t.reset();
}
