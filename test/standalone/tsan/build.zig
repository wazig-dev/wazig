//! Programs with the thread sanitizer link, run, and report data races.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the programs");
    b.default_step = test_step;

    // The thread sanitizer needs libc++, which takes long to compile for each target.
    const musl_only = b.option(bool, "musl-only", "Only test programs for x86_64-linux-musl") orelse false;
    const has_shared_musl = b.option(bool, "shared-musl", "Also run the program that needs /lib/ld-musl-x86_64.so.1") orelse false;

    const host = &b.graph.host.result;
    const can_run = host.os.tag == .linux and host.cpu.arch == .x86_64;

    const musl = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl });
    testZig(b, test_step, musl, can_run);
    testC(b, test_step, .{ .target = musl, .linkage = .static, .run = can_run });
    testC(b, test_step, .{ .target = musl, .linkage = .static, .run = can_run, .use_lld = false });
    testC(b, test_step, .{ .target = musl, .linkage = .static, .run = can_run, .use_new_linker = true });
    testC(b, test_step, .{ .target = musl, .linkage = .dynamic, .run = can_run and has_shared_musl });

    const unsupported = b.addSystemCommand(&.{ b.graph.zig_exe, "build-exe", "-fsanitize-thread", "-target", "powerpc64le-linux-musl" });
    unsupported.addFileArg(b.path("main.zig"));
    unsupported.expectExitCode(1);
    unsupported.expectStdErrMatch("error: thread sanitization is not supported for powerpc64le with musl; use glibc instead");
    test_step.dependOn(&unsupported.step);

    if (musl_only) return;

    const glibc = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu });
    testZig(b, test_step, glibc, can_run);
    testC(b, test_step, .{ .target = glibc, .linkage = .dynamic, .run = can_run });
    testC(b, test_step, .{ .target = glibc, .linkage = .dynamic, .run = can_run, .use_new_linker = true });

    // Compiling it for macOS requires system headers that aren't present during cross-compilation.
    if (host.os.tag == .macos) testZig(b, test_step, b.graph.host, false);

    for ([_]std.Target.Query{
        .{ .os_tag = .linux, .cpu_arch = .aarch64, .abi = .musl },
        .{ .os_tag = .linux, .cpu_arch = .aarch64_be, .abi = .musl },
        .{ .os_tag = .linux, .cpu_arch = .loongarch64, .abi = .musl },
        .{ .os_tag = .linux, .cpu_arch = .riscv64, .abi = .musl },
        .{ .os_tag = .linux, .cpu_arch = .powerpc64le, .abi = .gnu },

        // powerpc64, powerpc64le, and riscv64 are not supported by TSan yet.
        .{ .os_tag = .freebsd, .cpu_arch = .aarch64 },
        .{ .os_tag = .freebsd, .cpu_arch = .x86_64 },

        .{ .os_tag = .netbsd, .cpu_arch = .x86_64 },

        // TSan doesn't have full support for windows yet.
    }) |query| testZig(b, test_step, b.resolveTargetQuery(query), false);
}

fn addZig(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "race",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = .debug,
            .sanitize_thread = true,
        }),
    });
}

fn testZig(b: *std.Build, test_step: *std.Build.Step, target: std.Build.ResolvedTarget, can_run: bool) void {
    const program = addZig(b, target);
    if (can_run) expectRace(test_step, addRun(b, program)) else program.getEmittedBin().addStepDependencies(test_step);
}

fn testC(b: *std.Build, test_step: *std.Build.Step, options: struct {
    target: std.Build.ResolvedTarget,
    linkage: std.builtin.LinkMode,
    run: bool,
    use_lld: ?bool = null,
    use_new_linker: ?bool = null,
}) void {
    const program = b.addExecutable(.{
        .name = "libc",
        .linkage = options.linkage,
        .use_lld = options.use_lld,
        .root_module = b.createModule(.{
            .target = options.target,
            .optimize = .debug,
            .link_libc = true,
            .sanitize_thread = true,
            // Its runtime library needs a newer musl than some distributions have.
            .sanitize_c = .off,
        }),
    });
    program.use_new_linker = options.use_new_linker;
    program.root_module.addCSourceFile(.{ .file = b.path("libc.c") });
    if (!options.run) return program.getEmittedBin().addStepDependencies(test_step);

    const no_race = addRun(b, program);
    no_race.expectStdErrEqual("");
    no_race.expectStdOutEqual("ok\n");
    test_step.dependOn(&no_race.step);

    const race = addRun(b, program);
    race.addArg("race");
    expectRace(test_step, race);
}

fn addRun(b: *std.Build, program: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(program);
    // Some distributions do not have glibc.
    run.skip_foreign_checks = program.rootModuleTarget().isGnuLibC();
    return run;
}

fn expectRace(test_step: *std.Build.Step, run: *std.Build.Step.Run) void {
    run.expectStdErrMatch("WARNING: ThreadSanitizer: data race");
    run.expectExitCode(66);
    test_step.dependOn(&run.step);
}
