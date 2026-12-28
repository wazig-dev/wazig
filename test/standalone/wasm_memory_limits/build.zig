const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const wasm32_wasi = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });
    const wasm32_freestanding = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm64_freestanding = b.resolveTargetQuery(.{
        .cpu_arch = .wasm64,
        .os_tag = .freestanding,
    });

    const grow = b.addExecutable(.{
        .name = "growable-heap",
        .root_module = b.createModule(.{
            .target = wasm32_wasi,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_lld = false,
    });
    grow.initial_memory = 32 * 1024 * 1024;
    grow.max_memory = 4 * 1024 * 1024 * 1024;
    grow.root_module.addCSourceFile(.{ .file = b.path("grow.c") });

    const memory4g = b.addExecutable(.{
        .name = "memory-4g",
        .root_module = b.createModule(.{
            .root_source_file = b.path("empty.zig"),
            .target = wasm32_freestanding,
            .optimize = optimize,
        }),
        .use_lld = false,
    });
    memory4g.entry = .disabled;
    memory4g.initial_memory = 4 * 1024 * 1024 * 1024;
    memory4g.max_memory = 4 * 1024 * 1024 * 1024;

    const memory64 = b.addExecutable(.{
        .name = "memory-64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("empty.zig"),
            .target = wasm64_freestanding,
            .optimize = optimize,
        }),
        .use_lld = false,
    });
    memory64.entry = .disabled;
    memory64.global_base = 5 * 1024 * 1024 * 1024;
    memory64.initial_memory = 6 * 1024 * 1024 * 1024;
    memory64.max_memory = std.math.maxInt(u64) - (std.wasm.page_size - 1);

    const far_pointers_object = b.addObject(.{
        .name = "far-pointers-object",
        .root_module = b.createModule(.{
            .root_source_file = b.path("far_pointers_object.zig"),
            .target = wasm64_freestanding,
            .optimize = optimize,
        }),
        .use_llvm = false,
    });
    const far_pointers = b.addExecutable(.{
        .name = "far-pointers",
        .root_module = b.createModule(.{
            .root_source_file = b.path("far_pointers.zig"),
            .target = wasm64_freestanding,
            .optimize = optimize,
        }),
        .use_lld = false,
    });
    far_pointers.entry = .disabled;
    far_pointers.rdynamic = true;
    far_pointers.root_module.addObject(far_pointers_object);
    far_pointers.root_module.addAssemblyFile(b.path("far_pointers_object.s"));
    const run_far_pointers = b.addSystemCommand(&.{ "wasmtime", "run", "-W", "memory64=y", "--invoke", "check" });
    run_far_pointers.addArtifactArg(far_pointers);
    run_far_pointers.expectStdOutEqual("0\n");
    run_far_pointers.expectStdErrMatch("warning: using `--invoke`");

    const too_large = invalidMemoryCommand(b, "--max-memory=4295032832");
    too_large.expectExitCode(1);
    too_large.expectStdErrMatch("maximum memory value 4295032832 exceeds maximum 4294967296");

    const unaligned = invalidMemoryCommand(b, "--initial-memory=65537");
    unaligned.expectExitCode(1);
    unaligned.expectStdErrMatch("initial memory value 65537 is not 65536-byte aligned");

    const stack_overflow = invalidMemoryCommandArgs(b, &.{ "--stack", "4294967296" });
    stack_overflow.expectExitCode(1);
    stack_overflow.expectStdErrMatch("stack end address 4294967296 exceeds the 32-bit address space");

    const global_base_overflow = invalidMemoryCommand(b, "--global-base=4294900000");
    global_base_overflow.expectExitCode(1);
    global_base_overflow.expectStdErrMatch("stack end address");
    global_base_overflow.expectStdErrMatch("exceeds the 32-bit address space");

    const large_address = compileLargeAddress(b, optimize, "large_address.c", &.{"-fno-lld"});
    const large_address_self_hosted = compileLargeAddress(b, optimize, "large_address.zig", &.{ "-fno-lld", "-fno-llvm" });
    const large_address_lld = compileLargeAddress(b, optimize, "large_address.c", &.{ "-flld", "-fstrip" });
    const validate_large_address = validate(b, large_address, "large-address.cwasm");
    const validate_large_address_self_hosted = validate(b, large_address_self_hosted, "large-address-self-hosted.cwasm");
    const validate_large_address_lld = validate(b, large_address_lld, "large-address-lld.cwasm");

    const run = b.addRunArtifact(grow);
    const run_step = b.step("run", "Run memory limit tests");
    run_step.dependOn(&run.step);
    run_step.dependOn(&memory4g.step);
    run_step.dependOn(&memory64.step);
    run_step.dependOn(&run_far_pointers.step);
    run_step.dependOn(&too_large.step);
    run_step.dependOn(&unaligned.step);
    run_step.dependOn(&stack_overflow.step);
    run_step.dependOn(&global_base_overflow.step);
    run_step.dependOn(&validate_large_address.step);
    run_step.dependOn(&validate_large_address_self_hosted.step);
    run_step.dependOn(&validate_large_address_lld.step);

    for ([_][]const []const u8{ &.{ "imported_memory.c", "-fno-lld" }, &.{ "imported_memory.c", "-flld" }, &.{ "imported_memory.zig", "-fllvm" }, &.{ "imported_memory.zig", "-fno-llvm" } }) |source_and_option| {
        for ([_][]const u8{ "generic", "mvp" }) |cpu| {
            const command = b.addSystemCommand(&.{
                b.graph.zig_exe, "build-exe",    "-target",         "wasm32-freestanding",      b.fmt("-O{t}", .{optimize}),
                "-fno-entry",    "--export=sum", "--import-memory", b.fmt("-mcpu={s}", .{cpu}), source_and_option[1],
            });
            command.addFileArg(b.path(source_and_option[0]));
            // Without bulk memory, the module must not need it.
            const run_sum = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "sum" });
            if (std.mem.eql(u8, cpu, "mvp")) run_sum.addArgs(&.{ "-W", "bulk-memory=n" });
            run_sum.addArg("--preload");
            run_sum.addPrefixedFileArg("env=", b.path("used_memory.wat"));
            run_sum.addFileArg(command.addPrefixedOutputFileArg("-femit-bin=", "imported-memory.wasm"));
            run_sum.expectStdOutEqual("7\n");
            run_sum.expectStdErrMatch("warning: using `--invoke`");
            run_step.dependOn(&run_sum.step);
        }
    }

    // Only link by default, because running needs Wasmtime.
    const link_step = b.step("link", "Link the programs without running them");
    for (run_step.dependencies.items) |run_program| {
        for (run_program.dependencies.items) |link_program| link_step.dependOn(link_program);
    }
    b.default_step = link_step;
}

fn compileLargeAddress(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    source: []const u8,
    options: []const []const u8,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-entry",
        "--export=check",
        "--global-base=2147483648",
    });
    command.addArgs(options);
    command.addFileArg(b.path(source));
    return command.addPrefixedOutputFileArg("-femit-bin=", "large-address.wasm");
}

fn validate(b: *std.Build, input: std.Build.LazyPath, name: []const u8) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{ "wasmtime", "compile", "-o" });
    _ = command.addOutputFileArg(name);
    command.addFileArg(input);
    return command;
}

fn invalidMemoryCommand(b: *std.Build, option: []const u8) *std.Build.Step.Run {
    return invalidMemoryCommandArgs(b, &.{option});
}

fn invalidMemoryCommandArgs(b: *std.Build, options: []const []const u8) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-fno-lld",
        "-fno-entry",
    });
    command.addArgs(options);
    command.addFileArg(b.path("empty.zig"));
    _ = command.addPrefixedOutputFileArg("-femit-bin=", "invalid.wasm");
    return command;
}
