pub fn build(b: *Build) void {
    const test_step = b.step("test", "Test the new ELF linker");
    b.default_step = test_step;

    if (b.graph.host.result.cpu.arch == .x86_64 and b.graph.host.result.os.tag == .linux) {
        addOne(b, test_step, b.graph.host, false, .static, false, false, "elf2-hello-native-selfhosted-static");
        addOne(b, test_step, b.graph.host, false, .dynamic, false, false, "elf2-hello-native-selfhosted-dynamic");
        addOne(b, test_step, b.graph.host, false, .static, true, false, "elf2-hello-native-selfhosted-static-pie");
        addOne(b, test_step, b.graph.host, false, .dynamic, true, false, "elf2-hello-native-selfhosted-dynamic-pie");
        addOne(b, test_step, b.graph.host, true, .static, false, false, "elf2-hello-native-llvm-static");
        addOne(b, test_step, b.graph.host, true, .dynamic, false, false, "elf2-hello-native-llvm-dynamic");
    }

    const x86_64_linux_target: Build.ResolvedTarget = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
    });
    addOne(b, test_step, x86_64_linux_target, false, .static, false, false, "elf2-hello-selfhosted-static");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, false, "elf2-hello-selfhosted-static-pie");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, false, "elf2-hello-llvm-static");
    addOne(b, test_step, x86_64_linux_target, false, .static, false, true, "elf2-hello-selfhosted-static-libc");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, true, "elf2-hello-selfhosted-static-libc-pie");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, true, "elf2-hello-llvm-static-libc");

    addArchives(b, test_step, x86_64_linux_target);
}

/// Of a static library, a program only contains what it needs.
fn addArchives(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const exe = b.addExecutable(.{
        .name = "elf2-archives",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
        .linkage = .static,
    });
    exe.use_new_linker = true;
    exe.root_module.addCSourceFiles(.{ .files = &.{ "archives/main.c", "archives/common.c" }, .flags = &.{"-fcommon"} });
    for ([_][]const []const u8{
        &.{"archives/first.c"},
        &.{ "archives/second_unneeded.c", "archives/second.c" },
    }, [_][]const u8{ "first", "second" }) |files, name| {
        const lib = b.addLibrary(.{
            .name = name,
            .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
            .linkage = .static,
        });
        lib.root_module.addCSourceFiles(.{ .files = files, .flags = &.{"-fcommon"} });
        exe.root_module.linkLibrary(lib);
    }

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("1 2 0\n1 5 0 0.5\n");
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

fn addOne(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    use_llvm: bool,
    link_mode: std.lang.LinkMode,
    pie: bool,
    force_link_libc: bool,
    name: []const u8,
) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("hello.zig"),
        .target = target,
        .optimize = .debug,
        .link_libc = link_mode == .dynamic or force_link_libc,
    });
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = mod,
        .linkage = link_mode,
    });
    exe.use_new_linker = true;
    exe.use_llvm = use_llvm;
    if (pie) exe.pie = true;

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("Hello, World!\n");
    run.skip_foreign_checks = true;

    test_step.dependOn(&run.step);
}

const std = @import("std");
const Build = std.Build;
