const std = @import("std");
const linux = std.os.linux;
const builtin = @import("builtin");
const root = @import("root");

pub const Panicked = error{Panicked};

var way_back: usize = 0;
var said_b: [160]u8 = undefined;
var said_n: usize = 0;

pub fn said() []const u8 {
    return said_b[0..said_n];
}

pub fn run(comptime f: anytype, args: anytype) Panicked!Returned(f) {
    const Call = struct {
        args: @TypeOf(args),
        result: Returned(f) = undefined,

        fn make(call: *anyopaque) callconv(.c) void {
            const c: *@This() = @ptrCast(@alignCast(call));
            c.result = @call(.auto, f, c.args);
        }
    };
    if (builtin.is_test) root.beforePanic = &goBack;
    var call = Call{ .args = args };
    const outer = way_back;
    defer way_back = outer;
    if (@as(*const Enter, @ptrCast(&enter))(&Call.make, &call, &way_back) == panicked) return error.Panicked;
    return call.result;
}

fn Returned(comptime f: anytype) type {
    return @typeInfo(@TypeOf(f)).@"fn".return_type.?;
}

pub fn outside(comptime f: anytype, args: anytype) Returned(f) {
    const inner = way_back;
    way_back = 0;
    defer way_back = inner;
    return @call(.auto, f, args);
}

pub fn handler(comptime f: fn (linux.SIG) void) fn (linux.SIG) callconv(.c) void {
    return struct {
        fn on(signal: linux.SIG) callconv(.c) void {
            outside(f, .{signal});
        }
    }.on;
}

pub fn handlerWithInfo(comptime f: fn (*const linux.siginfo_t) void) fn (linux.SIG, *const linux.siginfo_t, ?*anyopaque) callconv(.c) void {
    return struct {
        fn on(_: linux.SIG, info: *const linux.siginfo_t, _: ?*anyopaque) callconv(.c) void {
            outside(f, .{info});
        }
    }.on;
}

pub fn goBack(cause: []const u8) void {
    const to = way_back;
    if (to == 0) return;
    way_back = 0;
    said_n = @min(cause.len, said_b.len);
    @memcpy(said_b[0..said_n], cause[0..said_n]);
    @as(*const Leave, @ptrCast(&leave))(to);
}

const returned = 0;
const panicked = 1;
const Enter = fn (f: *const fn (*anyopaque) callconv(.c) void, arg: *anyopaque, saved_sp: *usize) callconv(.c) usize;
const Leave = fn (sp: usize) callconv(.c) noreturn;

const saves = switch (builtin.cpu.arch) {
    .x86_64 =>
    \\ pushq %%rbp
    \\ movq %%rsp, %%rbp
    \\ pushq %%rbx
    \\ pushq %%r12
    \\ pushq %%r13
    \\ pushq %%r14
    \\ pushq %%r15
    \\ subq $8, %%rsp
    \\ stmxcsr (%%rsp)
    \\ fnstcw 4(%%rsp)
    \\
    ,
    .aarch64 =>
    \\ stp x29, x30, [sp, #-176]!
    \\ mov x29, sp
    \\ stp x19, x20, [sp, #16]
    \\ stp x21, x22, [sp, #32]
    \\ stp x23, x24, [sp, #48]
    \\ stp x25, x26, [sp, #64]
    \\ stp x27, x28, [sp, #80]
    \\ stp d8, d9, [sp, #96]
    \\ stp d10, d11, [sp, #112]
    \\ stp d12, d13, [sp, #128]
    \\ stp d14, d15, [sp, #144]
    \\ mrs x9, fpcr
    \\ str x9, [sp, #160]
    \\
    ,
    else => @compileError("src/contain.zig: the registers a call keeps on this processor"),
};

const restores_and_returns = switch (builtin.cpu.arch) {
    .x86_64 =>
    \\ ldmxcsr (%%rsp)
    \\ fldcw 4(%%rsp)
    \\ addq $8, %%rsp
    \\ popq %%r15
    \\ popq %%r14
    \\ popq %%r13
    \\ popq %%r12
    \\ popq %%rbx
    \\ popq %%rbp
    \\ retq
    ,
    .aarch64 =>
    \\ ldr x9, [sp, #160]
    \\ msr fpcr, x9
    \\ ldp d14, d15, [sp, #144]
    \\ ldp d12, d13, [sp, #128]
    \\ ldp d10, d11, [sp, #112]
    \\ ldp d8, d9, [sp, #96]
    \\ ldp x27, x28, [sp, #80]
    \\ ldp x25, x26, [sp, #64]
    \\ ldp x23, x24, [sp, #48]
    \\ ldp x21, x22, [sp, #32]
    \\ ldp x19, x20, [sp, #16]
    \\ ldp x29, x30, [sp], #176
    \\ ret
    ,
    else => unreachable,
};

fn enter() callconv(.naked) void {
    asm volatile (saves ++ switch (builtin.cpu.arch) {
            .x86_64 =>
            \\ movq %%rsp, (%%rdx)
            \\ movq %%rdi, %%rax
            \\ movq %%rsi, %%rdi
            \\ callq *%%rax
            \\ movl %[returned], %%eax
            \\
            ,
            .aarch64 =>
            \\ mov x9, sp
            \\ str x9, [x2]
            \\ mov x9, x0
            \\ mov x0, x1
            \\ blr x9
            \\ mov x0, %[returned]
            \\
            ,
            else => unreachable,
        } ++ restores_and_returns
        :
        : [returned] "i" (returned),
    );
}

fn leave() callconv(.naked) void {
    asm volatile (switch (builtin.cpu.arch) {
            .x86_64 =>
            \\ movq %%rdi, %%rsp
            \\ cld
            \\ movl %[panicked], %%eax
            \\
            ,
            .aarch64 =>
            \\ mov sp, x0
            \\ mov x0, %[panicked]
            \\
            ,
            else => unreachable,
        } ++ restores_and_returns
        :
        : [panicked] "i" (panicked),
    );
}

const Probe = fn (f: *const fn (*anyopaque) callconv(.c) void, arg: *anyopaque, saved_sp: *usize, enter: *const anyopaque) callconv(.c) usize;

fn probe() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .x86_64 => asm volatile (saves ++
                \\ movq $0x1fc0, %%rax
                \\ pushq %%rax
                \\ ldmxcsr (%%rsp)
                \\ movq $0x101, %%rbx
                \\ movq $0x102, %%rbp
                \\ movq $0x103, %%r12
                \\ movq $0x104, %%r13
                \\ movq $0x105, %%r14
                \\ movq $0x106, %%r15
                \\ pushq %%rsp
                \\ callq *%%rcx
                \\ popq %%rcx
                \\ subq %%rsp, %%rcx
                \\ subq $0x101, %%rbx
                \\ subq $0x102, %%rbp
                \\ subq $0x103, %%r12
                \\ subq $0x104, %%r13
                \\ subq $0x105, %%r14
                \\ subq $0x106, %%r15
                \\ stmxcsr (%%rsp)
                \\ popq %%rdx
                \\ andq $0xffc0, %%rdx
                \\ subq $0x1fc0, %%rdx
                \\ orq %%rdx, %%rcx
                \\ orq %%rbx, %%rcx
                \\ orq %%rbp, %%rcx
                \\ orq %%r12, %%rcx
                \\ orq %%r13, %%rcx
                \\ orq %%r14, %%rcx
                \\ orq %%r15, %%rcx
                \\ shlq $8, %%rcx
                \\ orq %%rcx, %%rax
                \\
            ++ restores_and_returns),
        .aarch64 => asm volatile (saves ++ aarch64_marks ++
                \\ mov x9, #0xc00000
                \\ msr fpcr, x9
                \\ mov x9, sp
                \\ stp x9, xzr, [sp, #-16]!
                \\ blr x3
                \\ ldp x10, xzr, [sp], #16
                \\ mov x9, sp
                \\ sub x10, x10, x9
                \\ mrs x9, fpcr
                \\ eor x9, x9, #0xc00000
                \\ orr x10, x10, x9
                \\
            ++ aarch64_marks_gone ++
                \\ orr x0, x0, x10, lsl #8
                \\
            ++ restores_and_returns),
        else => unreachable,
    }
}

const aarch64_marks = marks: {
    var text: []const u8 = "";
    for (19..30) |r| text = text ++ std.fmt.comptimePrint(" mov x{d}, #0x{d}\n", .{ r, 100 + r });
    for (8..16) |r| text = text ++ std.fmt.comptimePrint(" mov x9, #0x{d}\n fmov d{d}, x9\n", .{ 200 + r, r });
    break :marks text;
};

const aarch64_marks_gone = gone: {
    var text: []const u8 = "";
    for (19..30) |r| text = text ++ std.fmt.comptimePrint(" sub x9, x{d}, #0x{d}\n orr x10, x10, x9\n", .{ r, 100 + r });
    for (8..16) |r| text = text ++ std.fmt.comptimePrint(" fmov x9, d{d}\n sub x9, x9, #0x{d}\n orr x10, x10, x9\n", .{ r, 200 + r });
    break :gone text;
};

fn changeKeptRegisters() void {
    switch (builtin.cpu.arch) {
        .x86_64 => asm volatile (
            \\ movq $0x1f80, %%rax
            \\ pushq %%rax
            \\ ldmxcsr (%%rsp)
            \\ popq %%rax
            \\ xorl %%ebx, %%ebx
            \\ xorl %%r12d, %%r12d
            \\ xorl %%r13d, %%r13d
            \\ xorl %%r14d, %%r14d
            \\ xorl %%r15d, %%r15d
            ::: .{ .rax = true, .rbx = true, .r12 = true, .r13 = true, .r14 = true, .r15 = true, .cc = true, .memory = true }),
        .aarch64 => asm volatile (
            \\ msr fpcr, xzr
            \\ mov x19, xzr
            \\ mov x20, xzr
            \\ mov x21, xzr
            \\ mov x22, xzr
            \\ mov x23, xzr
            \\ mov x24, xzr
            \\ mov x25, xzr
            \\ mov x26, xzr
            \\ mov x27, xzr
            \\ mov x28, xzr
            \\ fmov d8, xzr
            \\ fmov d9, xzr
            \\ fmov d10, xzr
            \\ fmov d11, xzr
            \\ fmov d12, xzr
            \\ fmov d13, xzr
            \\ fmov d14, xzr
            \\ fmov d15, xzr
            ::: .{ .x19 = true, .x20 = true, .x21 = true, .x22 = true, .x23 = true, .x24 = true, .x25 = true, .x26 = true, .x27 = true, .x28 = true, .v8 = true, .v9 = true, .v10 = true, .v11 = true, .v12 = true, .v13 = true, .v14 = true, .v15 = true, .memory = true }),
        else => unreachable,
    }
}

fn elementAt(list: []const u8, i: usize) u8 {
    changeKeptRegisters();
    return list[i];
}

test "a panic in a contained call is an error of that call, with its cause; the next call is as any other" {
    if (!std.debug.runtime_safety) return error.SkipZigTest;
    const list: []const u8 = "abc";
    try std.testing.expectEqual('b', try run(elementAt, .{ list, 1 }));
    for (0..3) |i| {
        try std.testing.expectError(error.Panicked, run(elementAt, .{ list, 3 + i }));
        var b: [60]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&b, "index out of bounds: index {d}, len 3", .{3 + i}), said());
        try std.testing.expectEqual(0, way_back);
        try std.testing.expectEqual('c', try run(elementAt, .{ list, 2 }));
    }
}

test "the registers and the stack that a call must leave as they were are so, also when it panics" {
    if (!std.debug.runtime_safety) return error.SkipZigTest;
    root.beforePanic = &goBack;
    const Case = struct {
        i: usize,
        fn make(case: *anyopaque) callconv(.c) void {
            std.mem.doNotOptimizeAway(elementAt("abc", @as(*@This(), @ptrCast(@alignCast(case))).i));
        }
    };
    defer way_back = 0;
    for ([_]usize{ 1, 7 }, [_]usize{ returned, panicked }) |i, want| {
        var case = Case{ .i = i };
        try std.testing.expectEqual(want, @as(*const Probe, @ptrCast(&probe))(&Case.make, &case, &way_back, &enter));
    }
}

fn containedElementAt(list: []const u8, i: usize) Panicked!u8 {
    return run(elementAt, .{ list, i });
}

fn elementAtOutside(list: []const u8, i: usize) u8 {
    return outside(elementAt, .{ list, i });
}

fn containsOneOfItsOwn(list: []const u8, inner: usize, last: usize) !u8 {
    try std.testing.expectError(error.Panicked, outside(containedElementAt, .{ list, inner }));
    return elementAt(list, last);
}

test "awl's own code within a contained call can contain another; the outer one is contained afterwards too" {
    if (!std.debug.runtime_safety) return error.SkipZigTest;
    try std.testing.expectEqual('a', try run(containsOneOfItsOwn, .{ "abc", 5, 0 }));
    try std.testing.expectError(error.Panicked, run(containsOneOfItsOwn, .{ "abc", 5, 9 }));
    try std.testing.expectEqualStrings("index out of bounds: index 9, len 3", said());
}

fn panicsInAHandler(_: linux.SIG) void {
    @panic("in a handler");
}

fn panicsInAHandlerWithInfo(_: *const linux.siginfo_t) void {
    @panic("in a handler");
}

fn quietHandler(_: linux.SIG) void {}

fn raise(signal: linux.SIG) void {
    _ = linux.kill(linux.getpid(), signal);
}

fn raiseAndPanic(signal: linux.SIG) void {
    raise(signal);
    @panic("after the handler");
}

test "a panic outside, in awl's own code within a contained call, or in a signal handler ends the process" {
    if (!std.debug.runtime_safety) return error.SkipZigTest;
    const Child = struct {
        fn afterOne() void {
            _ = run(elementAt, .{ "abc", 5 }) catch @panic("outside");
        }
        fn within() void {
            _ = run(elementAtOutside, .{ "abc", 5 }) catch return;
        }
        fn handled() void {
            _ = linux.sigaction(.USR1, &.{ .handler = .{ .handler = &handler(panicsInAHandler) }, .mask = linux.sigemptyset(), .flags = 0 }, null);
            run(raise, .{.USR1}) catch return;
        }
        fn handledWithInfo() void {
            _ = linux.sigaction(.USR1, &.{ .handler = .{ .sigaction = &handlerWithInfo(panicsInAHandlerWithInfo) }, .mask = linux.sigemptyset(), .flags = linux.SA.SIGINFO }, null);
            run(raise, .{.USR1}) catch return;
        }
        fn handledQuietly() void {
            _ = linux.sigaction(.USR1, &.{ .handler = .{ .handler = &handler(quietHandler) }, .mask = linux.sigemptyset(), .flags = 0 }, null);
            run(raiseAndPanic, .{.USR1}) catch return;
        }
        fn end(child: *const fn () void) !u32 {
            const pid = linux.fork();
            if (pid == 0) {
                const nowhere = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
                _ = linux.dup2(@intCast(nowhere), 2);
                child();
                linux.exit_group(7);
            }
            var status: u32 = 0;
            try std.testing.expectEqual(pid, linux.wait4(@intCast(pid), &status, 0, null));
            return status;
        }
    };
    for ([_]*const fn () void{ &Child.afterOne, &Child.within, &Child.handled, &Child.handledWithInfo }) |child|
        try std.testing.expect(linux.W.IFSIGNALED(try Child.end(child)));
    try std.testing.expectEqual(7, linux.W.EXITSTATUS(try Child.end(&Child.handledQuietly)));
}
