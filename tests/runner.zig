//! The test runner of `zig build test`. It holds every unit test to four rules, so that none needs to be remembered:
//!   level     a test runs without the network, other programs, waiting or writing files: the kernel refuses the call
//!             and the test fails with its name and the fixture to use. The exceptions are the names in
//!             tests/system_tests.txt; lint prints those a branch adds (tests/testlint.py).
//!   clock     time stands still at a fixed moment. A test that read the clock runs again at each of `moments`.
//!   isolation a test that leaves a descriptor open, a child running, a signal blocked, another folder or environment,
//!             or a fake switched on fails.
//!   cost      `zig build test-report` says what each test took, slowest first, and runs them in other orders too.
const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;

pub const std_options: std.Options = .{ .logFn = log };

/// src/fake.zig finds it here. `at` is null while a system test runs: the real clock.
pub const Clock = struct {
    at: ?u64 = null, // ns since 1970; the monotonic clock too, which counts from nowhere in particular
    reads: usize = 0,
};
pub var clock: Clock = .{};
/// src/fake.zig puts a function here that says which fake is still switched on, and switches it off
pub var leftFake: ?*const fn () ?[]const u8 = null;
/// src/contain.zig puts a function here that goes back to the call that contains the panic, if there is one
pub var beforePanic: *const fn ([]const u8) void = &nothingContained;
pub const panic = std.debug.FullPanic(struct {
    fn panicked(msg: []const u8, from: ?usize) noreturn {
        beforePanic(msg);
        std.debug.defaultPanic(msg, from);
    }
}.panicked);
fn nothingContained(_: []const u8) void {}

const Moment = struct { name: []const u8, sec: u64 };
const moments = [_]Moment{ // the first is the one every test gets
    .{ .name = "2026-06-17 12:00:00", .sec = 1781697600 },
    .{ .name = "2028-02-29 00:00:00, a leap day", .sec = 1835395200 },
    .{ .name = "2026-12-31 23:59:59, the year's last second", .sec = 1798761599 },
    .{ .name = "2027-03-14 07:00:00, New York's clocks go forward", .sec = 1805007600 },
    .{ .name = "2027-10-31 01:00:00, Berlin's clocks go back", .sec = 1824944400 },
    .{ .name = "2038-01-19 03:14:08, past 32 bits", .sec = 2147483648 },
};

const listed = @embedFile("system_tests.txt");

fn isSystem(name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, listed, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, l, name)) return true;
    return false;
}

var now_running: []const u8 = "";
var sealed = false;
var thorough = false;
var init_g: std.process.Init.Minimal = undefined;
var log_err_count: usize = 0;

// ---- level ----

const Rule = struct { nr: usize, why: []const u8 };
const net = "the network: answer the request with fake.wire (src/fake.zig)";
const program = "another program: answer the command with fake.shell (src/fake.zig)";
const waits = "waiting: move the clock with fake.pass (src/fake.zig)";
const files = "writing files: give the function its text, not a path";

fn rules() []const Rule {
    comptime {
        var out: []const Rule = &.{};
        for (.{
            .{ net, .{ "socket", "socketpair", "connect", "bind", "listen", "accept4", "sendto", "sendmsg" } },
            .{ program, .{ "fork", "vfork", "clone", "clone3", "execve", "execveat" } },
            .{ waits, .{ "nanosleep", "clock_nanosleep", "timerfd_create", "setitimer", "epoll_create1" } },
            .{ files, .{ "creat", "mkdir", "mkdirat", "mknodat", "rename", "renameat", "renameat2", "unlink", "unlinkat", "rmdir", "link", "linkat", "symlink", "symlinkat", "chmod", "fchmodat", "truncate", "utimensat", "chdir" } },
        }) |group| for (group[1]) |name| {
            if (@hasField(linux.SYS, name)) out = out ++ [_]Rule{.{ .nr = @intFromEnum(@field(linux.SYS, name)), .why = group[0] }};
        };
        return out;
    }
}

const Insn = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const Prog = extern struct { len: u16, filter: [*]const Insn };

/// From here on this process cannot do what `rules` names, nor open a file for writing (/dev/null is one too), nor poll
/// with a time to wait. A refused call raises SIGSYS, whose handler prints the trace.
fn seal() void {
    const ld = 0x20;
    const jeq = 0x15;
    const jset = 0x45;
    const ret = 0x06;
    const trap = Insn{ .code = ret, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.TRAP };
    const allow = Insn{ .code = ret, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ALLOW };
    const write_bits: u32 = @bitCast(linux.O{ .ACCMODE = .RDWR, .CREAT = true });
    const any_write = write_bits | @as(u32, @bitCast(linux.O{ .ACCMODE = .WRONLY }));
    const f = comptime f: {
        var p: []const Insn = &.{.{ .code = ld, .jt = 0, .jf = 0, .k = 0 }};
        for (rules()) |r| p = p ++ [_]Insn{ .{ .code = jeq, .jt = 0, .jf = 1, .k = r.nr }, trap };
        for (.{ .{ "open", 24, any_write }, .{ "openat", 32, any_write }, .{ "poll", 32, 0xffffffff } }) |x| if (@hasField(linux.SYS, x[0])) {
            p = p ++ [_]Insn{ .{ .code = jeq, .jt = 0, .jf = 4, .k = @intFromEnum(@field(linux.SYS, x[0])) }, .{ .code = ld, .jt = 0, .jf = 0, .k = x[1] }, .{ .code = jset, .jt = 0, .jf = 1, .k = x[2] }, trap, allow };
        };
        break :f p ++ [_]Insn{allow};
    };
    const act = linux.Sigaction{ .handler = .{ .sigaction = refused }, .mask = linux.sigemptyset(), .flags = linux.SA.SIGINFO };
    _ = linux.sigaction(.SYS, &act, null);
    const prog = Prog{ .len = f.len, .filter = f.ptr };
    _ = linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
    if (linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &prog)) != .SUCCESS) @panic("the test runner could not install its seccomp filter");
    sealed = true;
}

fn refused(_: linux.SIG, info: *const linux.siginfo_t, ctx: ?*anyopaque) callconv(.c) void {
    const nr = info.fields.sigsys.syscall;
    const why = for (comptime rules()) |r| {
        if (r.nr == nr) break r.why;
    } else if (@hasField(linux.SYS, "poll") and nr == @intFromEnum(@field(linux.SYS, "poll"))) waits else files;
    const name = std.enums.tagName(linux.SYS, @enumFromInt(nr)) orelse "?";
    say("{s}: called {s}(). A unit test does no {s}\n", .{ now_running, name, why });
    const c = std.debug.cpu_context.fromPosixSignalContext(ctx);
    if (c) |*x| std.debug.dumpCurrentStackTrace(.{ .context = x, .allow_unsafe_unwind = true });
    linux.exit_group(1);
}

// ---- isolation ----

var open_b: [200]u8 = undefined;
var said_b: [260]u8 = undefined;

const World = struct {
    fds: std.StaticBitSet(256) = .initEmpty(),
    child: bool,
    blocked: linux.sigset_t,
    cwd: [512]u8 = @splat(0),

    fn look() World {
        var w = World{ .child = false, .blocked = undefined };
        for (0..256) |fd| w.fds.setValue(fd, linux.errno(linux.fcntl(@intCast(fd), linux.F.GETFD, 0)) == .SUCCESS);
        var info: linux.siginfo_t = undefined;
        w.child = linux.errno(linux.waitid(.ALL, 0, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null)) == .SUCCESS;
        _ = linux.sigprocmask(linux.SIG.BLOCK, null, &w.blocked);
        _ = linux.getcwd(&w.cwd, w.cwd.len);
        return w;
    }

    fn left(was: World) ?[]const u8 {
        if (leftFake) |f| if (f()) |what| return what;
        const is = look();
        if (is.fds.differenceWith(was.fds).findFirstSet()) |fd| {
            var pb: [64]u8 = undefined;
            const n = linux.readlink(std.fmt.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}) catch unreachable, &open_b, open_b.len);
            return std.fmt.bufPrint(&said_b, "descriptor {d} open ({s})", .{ fd, if (linux.errno(n) == .SUCCESS) open_b[0..n] else "?" }) catch "a descriptor open";
        }
        if (is.child and !was.child) return "a child process (wait for it)";
        if (!std.mem.eql(u8, std.mem.asBytes(&is.blocked), std.mem.asBytes(&was.blocked))) {
            _ = linux.sigprocmask(linux.SIG.SETMASK, &was.blocked, null);
            return "other signals blocked";
        }
        if (!std.mem.eql(u8, &is.cwd, &was.cwd)) return "another working directory";
        return null;
    }
};

// ---- one test ----

const Result = struct { status: enum { pass, skip, fail } = .pass, leaks: usize = 0, ns: u64 = 0, cpu_ns: u64 = 0, dated: bool = false };

fn ns(id: linux.clockid_t) u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(id, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// In one write: the build shows what has arrived when the result does
fn say(comptime f: []const u8, a: anytype) void {
    var b: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&b, f, a) catch b[0..];
    _ = linux.write(2, text.ptr, text.len);
}

fn runOnce(t: std.builtin.TestFn, r: *Result) void {
    const was = World.look();
    testing.environ = init_g.environ;
    testing.allocator_instance = .{};
    testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init_g.args), .environ = init_g.environ });
    log_err_count = 0;
    const cpu = ns(.PROCESS_CPUTIME_ID);
    const t0 = ns(.MONOTONIC);
    if (t.func()) |_| {} else |e| if (e == error.SkipZigTest) {
        r.status = .skip;
    } else {
        std.debug.print("{t}\n", .{e});
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
        r.status = .fail;
    }
    r.ns += ns(.MONOTONIC) - t0;
    r.cpu_ns += ns(.PROCESS_CPUTIME_ID) - cpu;
    testing.io_instance.deinit();
    r.leaks += testing.allocator_instance.detectLeaks();
    testing.allocator_instance.deinitWithoutLeakChecks();
    if (was.left()) |what| {
        say("{s} leaves {s}: the next test runs with it\n", .{ t.name, what });
        r.status = .fail;
    }
}

fn run(t: std.builtin.TestFn) Result {
    var r = Result{};
    now_running = t.name;
    if (isSystem(t.name)) {
        clock = .{};
        runOnce(t, &r);
        return r;
    }
    if (!sealed) seal();
    for (moments, 0..) |m, i| {
        clock = .{ .at = m.sec * std.time.ns_per_s };
        runOnce(t, &r);
        if (r.status != .pass) {
            if (i > 0) say("{s} passes at {s} and not at {s} (UTC)\n", .{ t.name, moments[0].name, m.name });
            break;
        }
        if (clock.reads == 0) break;
        r.dated = true;
        if (!thorough and r.ns > 20 * std.time.ns_per_ms) break; // test-report runs a slow one at every moment
    }
    return r;
}

// ---- the build's runner, over std.zig.Server; and the report ----

/// The tests in the order they run in: the system tests first, for the seal cannot be broken again.
var order: [4096]u32 = undefined;

fn setOrder(seed: ?u64) []const u32 {
    const fns = builtin.test_functions;
    var n: usize = 0;
    var first: usize = 0;
    for ([_]bool{ true, false }) |system| {
        first = n;
        for (fns, 0..) |f, i| if (isSystem(f.name) == system) {
            order[n] = @intCast(i);
            n += 1;
        };
        if (seed) |s| {
            var prng = std.Random.DefaultPrng.init(s);
            prng.random().shuffle(u32, order[first..n]);
        }
    }
    return order[0..n];
}

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    init_g = init;
    var fba_b: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&fba_b);
    const args = init.args.toSlice(fba.allocator()) catch @panic("too many arguments");
    var seed: ?u64 = null;
    var only: ?bool = null;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--listen=-")) return serve() catch |e| std.debug.panic("test runner: {t}", .{e});
        if (std.mem.eql(u8, a, "--unit")) only = false;
        if (std.mem.eql(u8, a, "--system")) only = true;
        if (std.mem.startsWith(u8, a, "--order=")) seed = std.fmt.parseInt(u64, a["--order=".len..], 10) catch @panic("--order=NUMBER");
    }
    thorough = seed == null;
    report(seed, only);
}

fn serve() !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var in_b: [4096]u8 = undefined;
    var out_b: [4096]u8 = undefined;
    var in: std.Io.File.Reader = .initStreaming(.stdin(), io, &in_b);
    var out: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_b);
    var server = try std.zig.Server.init(.{ .in = &in.interface, .out = &out.interface, .zig_version = builtin.zig_version_string });
    const tests = setOrder(null);
    while (true) switch ((try server.receiveMessage()).tag) {
        .exit => std.process.exit(0),
        .query_test_metadata => {
            const gpa = std.heap.page_allocator;
            var text: std.ArrayList(u8) = .empty;
            const names = try gpa.alloc(u32, tests.len);
            const panics = try gpa.alloc(u32, tests.len);
            try text.append(gpa, 0);
            for (tests, names, panics) |i, *n, *p| {
                n.* = @intCast(text.items.len);
                p.* = 0;
                try text.appendSlice(gpa, builtin.test_functions[i].name);
                try text.append(gpa, 0);
            }
            try server.serveTestMetadata(.{ .names = names, .expected_panic_msgs = panics, .string_bytes = text.items });
        },
        .run_test => {
            const index = try server.receiveBody_u32();
            try server.serveStringMessage(.test_started, &.{});
            const r = run(builtin.test_functions[tests[index]]);
            try server.serveTestResults(.{ .index = index, .flags = .{
                .status = switch (r.status) {
                    .pass => .pass,
                    .skip => .skip,
                    .fail => .fail,
                },
                .fuzz = false,
                .log_err_count = @intCast(@min(log_err_count, 1000)),
                .leak_count = @intCast(@min(r.leaks, 1000)),
            } });
        },
        else => std.process.exit(1),
    };
}

/// One line per test: "RESULT LEVEL MS CPU-MS NAME", LEVEL one of unit, dated (a unit test that read the clock) and
/// system. tests/test_report.py reads them.
fn report(seed: ?u64, only: ?bool) void {
    var bad = false;
    for (setOrder(seed)) |i| {
        const t = builtin.test_functions[i];
        if (only) |system| if (isSystem(t.name) != system) continue;
        const r = run(t);
        const failed = r.status == .fail or r.leaks > 0 or log_err_count > 0;
        bad = bad or failed;
        const ms = @as(f64, @floatFromInt(r.ns)) / std.time.ns_per_ms;
        const cpu = @as(f64, @floatFromInt(r.cpu_ns)) / std.time.ns_per_ms;
        std.debug.print("{s} {s} {d:.3} {d:.3} {s}\n", .{ if (failed) "FAIL" else if (r.status == .skip) "skip" else "ok", if (isSystem(t.name)) "system" else if (r.dated) "dated" else "unit", ms, cpu, t.name });
    }
    if (bad) std.process.exit(1);
}

pub fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    @disableInstrumentation();
    if (@intFromEnum(level) <= @intFromEnum(std.log.Level.err)) log_err_count +|= 1;
    if (@intFromEnum(level) <= @intFromEnum(testing.log_level)) std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
}
