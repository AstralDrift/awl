const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize_arg = b.option(std.builtin.OptimizeMode, "optimize", "Default ReleaseSmall (Debug for `zig build test`)");
    const optimize = optimize_arg orelse .ReleaseSmall;
    const release = optimize != .Debug;

    // `awl --version` prints the version from build.zig.zon and the commit it was built from:
    // -Dcommit=<sha>, else `git rev-parse HEAD` when the build root is a checkout's top level,
    // else "unknown" (a source tarball). The full hash is stored and the first 7 printed.
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", @import("build.zig.zon").version);
    opts.addOption([]const u8, "commit", b.option([]const u8, "commit", "Commit shown by --version (default: git rev-parse HEAD)") orelse gitCommit(b));
    // A/B variants for the arena (arena/notes/2026-11-01-less-but-better.md): a binary without the
    // skills index or without the todo tool, run through AWL_BIN against the default build. These
    // two options go once the arena has decided.
    opts.addOption(bool, "no_skills", b.option(bool, "no_skills", "Variant: no Agent Skills index in the system prompt") orelse false);
    opts.addOption(bool, "no_todo", b.option(bool, "no_todo", "Variant: no todo tool") orelse false);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = release,
        .unwind_tables = if (release) .none else null, // shortPanic prints no stack trace
        .single_threaded = true,
        .link_libc = false,
    });
    mod.addOptions("build_options", opts);
    const exe = b.addExecutable(.{ .name = "awl", .root_module = mod });
    b.installArtifact(exe);

    // zig build release: the published binaries. Baseline CPU and ReleaseSmall whatever
    // -Dtarget/-Dcpu/-Doptimize say, so the bytes depend only on the source and the Zig
    // version (scripts/release.sh pins it). zig-out/release/awl-linux-{x86_64,aarch64}.
    // Beside each, awl-linux-<arch>.debug: the same link with its symbols and DWARF, for
    // `gdb awl-linux-<arch>.debug core` (scripts/strip.zig cuts the shipped file from it).
    const rel = b.step("release", "Reproducible release binaries in zig-out/release (see scripts/release.sh)");
    const strip = b.addExecutable(.{ .name = "strip", .root_module = b.createModule(.{
        .root_source_file = b.path("scripts/strip.zig"),
        .target = b.graph.host,
    }) });
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const rel_mod = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux, .cpu_model = .baseline }),
            .optimize = .ReleaseSmall,
            .strip = false,
            .unwind_tables = .none,
            .single_threaded = true,
            .link_libc = false,
        });
        rel_mod.addOptions("build_options", opts);
        const rel_exe = b.addExecutable(.{ .name = "awl", .root_module = rel_mod });
        rel_exe.build_id = .initHexString(&@as([16]u8, @splat(0))); // strip.zig writes the id
        const name = b.fmt("awl-linux-{s}", .{@tagName(arch)});
        const cut = b.addRunArtifact(strip);
        cut.addFileArg(rel_exe.getEmittedBin());
        const debug = b.fmt("{s}.debug", .{name});
        rel.dependOn(&b.addInstallFileWithDir(cut.addOutputFileArg(name), .{ .custom = "release" }, name).step);
        rel.dependOn(&b.addInstallFileWithDir(cut.addOutputFileArg(debug), .{ .custom = "release" }, debug).step);
    }

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run awl").dependOn(&run.step);

    // Unit tests build in Debug unless -Doptimize says otherwise: ReleaseSmall turns off the
    // overflow, bounds and `unreachable` checks, so a bug a test hits would pass silently.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize_arg orelse .Debug,
        .single_threaded = true,
        .link_libc = false,
    });
    test_mod.addOptions("build_options", opts);
    const tests = b.addTest(.{ .root_module = test_mod });
    b.step("test", "Unit tests (Debug: runtime safety checks on)").dependOn(&b.addRunArtifact(tests).step);

    const lint = b.addSystemCommand(&.{ "sh", "tests/lint.sh", b.graph.zig_exe });
    b.step("lint", "zig fmt, project rules, LOG promises, commit figures, shellcheck, ruff, actionlint (tests/lint.sh)").dependOn(&lint.step);

    const check = b.addSystemCommand(&.{ "sh", "tests/check.sh" });
    check.addArtifactArg(exe);
    b.step("check", "Assert RSS / startup budgets").dependOn(&check.step);

    const e2e = b.addSystemCommand(&.{ "timeout", "20m", "bash", "tests/e2e.sh" });
    e2e.addArtifactArg(exe);
    const embed = b.addSystemCommand(&.{ "timeout", "20m", "bash", "tests/embed.sh" });
    embed.addArtifactArg(exe);
    embed.step.dependOn(&e2e.step); // one fake server at a time, readable output
    b.step("e2e", "End-to-end tests against tests/fake_sse.py").dependOn(&embed.step);

    const sbx = b.addSystemCommand(&.{ "timeout", "20m", "bash", "tests/sandbox.sh" });
    sbx.addArtifactArg(exe);
    // and what awl does without a working sandbox (AWL_SANDBOX=off; bubblewrap unable to start)
    const nosbx = b.addSystemCommand(&.{ "timeout", "5m", "bash", "tests/nosandbox.sh" });
    nosbx.addArtifactArg(exe);
    nosbx.step.dependOn(&sbx.step);
    b.step("sandbox", "Sandbox escape checks against tests/fake_sse.py").dependOn(&nosbx.step);
}

fn gitCommit(b: *std.Build) []const u8 {
    var code: u8 = 0;
    // --show-prefix prints an empty line only at the top level: a tarball unpacked inside
    // some other repository must not take that repository's commit.
    const out = b.runAllowFail(&.{ "git", "-C", b.build_root.path orelse ".", "rev-parse", "--show-prefix", "HEAD" }, &code, .ignore) catch return "unknown";
    var it = std.mem.splitScalar(u8, out, '\n');
    if ((it.next() orelse return "unknown").len != 0) return "unknown";
    const sha = it.next() orelse return "unknown";
    return if (sha.len == 40) sha else "unknown";
}
