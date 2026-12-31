//! Programs with musl start, their threads work, and so do functions that differ between targets or need
//! another syscall for an old kernel. A static program can use each public function.

const std = @import("std");

const Test = enum { run, compile };

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const all_targets = b.option(bool, "all-targets", "Also build for the targets that need QEMU") orelse false;
    const targets = [_]struct { std.Target.Query, Test }{
        .{ .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }, .run },
        .{ .{ .cpu_arch = .x86, .os_tag = .linux, .abi = .musl }, .run },
        .{ .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .musleabihf }, .compile },
    };
    for (targets) |target| addTest(b, test_step, target[0], target[1]);

    for ([_]std.Target.Cpu.Arch{ .x86_64, .x86 }) |arch| {
        addFunctionsTest(b, test_step, "functions", arch, .musl, &.{});
        addFunctionsTest(b, test_step, "soft_float", arch, .musl, &.{});
        addFunctionsTest(b, test_step, "old_kernel", arch, .musl, &.{});
        addFunctionsTest(b, test_step, "on_demand", arch, .musl, &.{});
        addFunctionsTest(b, test_step, "exit", arch, .musl, &.{});
        addFunctionsTest(b, test_step, "exit_too_late", arch, .musl, &.{});
        addFunctionsTest(b, test_step, "weak", arch, .musl, &.{});
        addFunctionsTest(b, test_step, "locks", arch, .musl, &.{});
    }
    for ([_]std.Target.Cpu.Arch{ .x86_64, .x86 }) |arch| addLtoTest(b, test_step, arch, &.{});
    if (b.option(bool, "qemu-user-static", "Also run programs for aarch64, mips and riscv with QEMU") orelse false) {
        addLtoTest(b, test_step, .riscv64, &.{"qemu-riscv64-static"});
        addLtoTest(b, test_step, .riscv32, &.{"qemu-riscv32-static"});
        // Some kernels for aarch64 have pages of 64 KiB. Without a reserved address range, QEMU looks for
        // free addresses by trial and error. If its pages are larger than those of the host, it sometimes
        // finds none, and `mmap` fails.
        for ([_][]const u8{ "functions", "on_demand", "exit", "weak", "locks" }) |name| {
            addFunctionsTest(b, test_step, name, .aarch64, .musl, &.{ "qemu-aarch64-static", "-R", "8G", "-p", "65536" });
            addFunctionsTest(b, test_step, name, .mips, .musleabihf, &.{"qemu-mips-static"});
        }
    }

    const check_functions = b.addExecutable(.{
        .name = "check_functions",
        .root_module = b.createModule(.{ .root_source_file = b.path("check_functions.zig"), .target = b.graph.host }),
    });
    for ([_]std.Target.Cpu.Arch{ .x86_64, .x86, .aarch64, .arm }) |arch| {
        addSmallTest(b, test_step, check_functions, "small.c", arch);
        addSmallTest(b, test_step, check_functions, "small.zig", arch);
        addSmallTest(b, test_step, check_functions, "small_printf.c", arch);
    }

    addSymbolsTest(b, test_step, .x86_64, &.{ "-DPTR64", "-DARCH_x86_64", "-DFAMILY_x86" });
    addSymbolsTest(b, test_step, .x86, &.{ "-DTIME32", "-DARCH_i386", "-DFAMILY_x86" });

    if (all_targets) for ([_]struct { std.Target.Cpu.Arch, std.Target.Abi }{
        .{ .aarch64, .musl },     .{ .aarch64_be, .musl },  .{ .loongarch64, .musl },
        .{ .mips, .musleabihf },  .{ .mips64, .muslabi64 }, .{ .powerpc, .musleabihf },
        .{ .powerpc64, .musl },   .{ .powerpc64le, .musl }, .{ .riscv32, .musl },
        .{ .riscv64, .musl },     .{ .s390x, .musl },       .{ .thumb, .musleabihf },
        .{ .armeb, .musleabihf }, .{ .arm, .musleabi },
    }) |target| {
        addTest(b, test_step, .{ .cpu_arch = target[0], .os_tag = .linux, .abi = target[1] }, .run);
    };
}

/// The compiler makes the shared libc of musl from the same list, with the same macros.
fn addSymbolsTest(
    b: *std.Build,
    test_step: *std.Build.Step,
    arch: std.Target.Cpu.Arch,
    macros: []const []const u8,
) void {
    const preprocess = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", b.fmt("{t}-linux-musl", .{arch}), "-E", "-P" });
    preprocess.addArgs(macros);
    const zig_lib: std.Build.LazyPath = .zig_lib;
    preprocess.addFileArg(zig_lib.path(b, "libc/musl/libc.S"));

    const generate = b.addRunArtifact(b.addExecutable(.{
        .name = "symbols",
        .root_module = b.createModule(.{ .root_source_file = b.path("symbols.zig"), .target = b.graph.host }),
    }));
    generate.addFileArg(preprocess.captureStdOut(.{}));

    const program = b.addExecutable(.{
        .name = b.fmt("symbols-{t}", .{arch}),
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux, .abi = .musl }),
            .link_libc = true,
        }),
    });
    program.root_module.addAssemblyFile(generate.captureStdOut(.{ .basename = "symbols.s" }));
    program.getEmittedBin().addStepDependencies(test_step);
}

fn addFunctionsTest(
    b: *std.Build,
    test_step: *std.Build.Step,
    name: []const u8,
    arch: std.Target.Cpu.Arch,
    abi: std.Target.Abi,
    emulator: []const []const u8,
) void {
    const is_soft_float = std.mem.eql(u8, name, "soft_float");
    const is_exit = std.mem.eql(u8, name, "exit");
    const is_too_late = std.mem.eql(u8, name, "exit_too_late");
    const source = b.path(if (is_too_late) "exit.c" else b.fmt("{s}.c", .{name}));
    const target = b.resolveTargetQuery(.{
        .cpu_arch = arch,
        .cpu_features_add = if (is_soft_float) std.Target.x86.featureSet(&.{.soft_float}) else .empty,
        .os_tag = .linux,
        .abi = abi,
    });
    const host = &b.graph.host.result;
    if (host.os.tag != .linux or host.cpu.arch != .x86_64) return;

    const c_program = b.addExecutable(.{
        .name = b.fmt("{s}-c-{t}", .{ name, arch }),
        .root_module = b.createModule(.{ .target = target, .optimize = .safe, .link_libc = true }),
    });
    c_program.root_module.addCSourceFile(.{ .file = source });

    const zig_program = b.addExecutable(.{
        .name = b.fmt("{s}-zig-{t}", .{ name, arch }),
        // With the other backend, wazig's part of the libc is a library without safety checks.
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("functions.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = true,
        }),
    });
    zig_program.root_module.addCSourceFile(.{ .file = source, .flags = &.{"-Dmain=c_main"} });

    for ([_]*std.Build.Step.Compile{ c_program, zig_program }) |program| {
        if (is_too_late) program.root_module.addCMacro("FIRST_CALL_IS_TOO_LATE", "1");
        if (is_soft_float) program.root_module.addCSourceFile(.{ .file = b.path("variadic.cpp") });
        // So it needs nothing from libc++.
        if (is_exit) program.root_module.addCSourceFile(.{
            .file = b.path("exit.cpp"),
            .flags = &.{ "-fno-exceptions", "-fno-threadsafe-statics" },
        });
        const run = std.Build.Step.Run.create(b, b.fmt("run {s}", .{program.name}));
        run.addArgs(emulator);
        run.addArtifactArg(program);
        run.expectExitCode(0);
        if (is_exit or is_too_late) run.expectStdOutEqual("ok\n");
        test_step.dependOn(&run.step);
    }
}

/// With link-time optimization, LLVM needs the CPU features also for global assembly, and the same types for
/// functions in C and Zig.
fn addLtoTest(
    b: *std.Build,
    test_step: *std.Build.Step,
    arch: std.Target.Cpu.Arch,
    emulator: []const []const u8,
) void {
    const host = &b.graph.host.result;
    if (host.os.tag != .linux or host.cpu.arch != .x86_64) return;

    for ([_][]const u8{ "c", "zig" }) |language| {
        const is_zig = std.mem.eql(u8, language, "zig");
        const program = b.addExecutable(.{
            .name = b.fmt("lto-{s}-{t}", .{ language, arch }),
            .root_module = b.createModule(.{
                .root_source_file = if (is_zig) b.path("lto.zig") else null,
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux, .abi = .musl }),
                .optimize = .fast,
                .link_libc = true,
            }),
        });
        program.lto = .full;
        program.root_module.addCSourceFile(.{
            .file = b.path("lto.c"),
            .flags = if (is_zig) &.{"-Dmain=c_main"} else &.{},
        });
        const run = std.Build.Step.Run.create(b, b.fmt("run {s}", .{program.name}));
        run.addArgs(emulator);
        run.addArtifactArg(program);
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }
}

/// A program only has the parts of the libc that it needs, although they are in one object file.
fn addSmallTest(
    b: *std.Build,
    test_step: *std.Build.Step,
    check_functions: *std.Build.Step.Compile,
    source: []const u8,
    arch: std.Target.Cpu.Arch,
) void {
    const abi: std.Target.Abi = if (arch == .arm) .musleabihf else .musl;
    const is_zig = std.mem.endsWith(u8, source, ".zig");
    const program = b.addExecutable(.{
        .name = b.fmt("{s}-{t}", .{ source, arch }),
        // With the other backend, wazig's part of the libc is a library.
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = if (is_zig) b.path(source) else null,
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux, .abi = abi }),
            .optimize = .small,
            .strip = false,
            .link_libc = true,
        }),
    });
    if (!is_zig) program.root_module.addCSourceFile(.{ .file = b.path(source) });

    const check = b.addRunArtifact(check_functions);
    check.addArtifactArg(program);
    check.addArgs(&.{ "main", "exit", "__libc_start_main" });
    check.addArgs(&.{ "-__aio_close", "-__funcs_on_exit", "-__pthread_exit", "-malloc" });
    check.addArg(if (std.mem.eql(u8, source, "small_printf.c")) "__stdio_exit" else "-__stdio_exit");
    check.expectExitCode(0);
    test_step.dependOn(&check.step);
}

fn addTest(b: *std.Build, test_step: *std.Build.Step, query: std.Target.Query, what: Test) void {
    const target = b.resolveTargetQuery(query);
    for ([_]std.builtin.OptimizeMode{ .debug, .safe }) |optimize| {
        const zig_program = b.addExecutable(.{
            .name = "threads-zig",
            .root_module = b.createModule(.{
                .root_source_file = b.path("threads.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const c_program = b.addExecutable(.{
            .name = "threads-c",
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        c_program.root_module.addCSourceFile(.{ .file = b.path("threads.c") });
        for ([_]*std.Build.Step.Compile{ zig_program, c_program }) |program| {
            switch (what) {
                .compile => program.getEmittedBin().addStepDependencies(test_step),
                .run => {
                    const run = b.addRunArtifact(program);
                    // Linux on x86_64 also runs programs for x86.
                    const host = &b.graph.host.result;
                    const is_native = host.os.tag == .linux and host.cpu.arch == .x86_64 and target.result.cpu.arch.isX86();
                    run.skip_foreign_checks = !is_native;
                    run.expectExitCode(0);
                    test_step.dependOn(&run.step);
                },
            }
        }
    }
}
