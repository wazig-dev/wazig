const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const normal = compileTable(b, optimize, "normal", &.{
        "--export-table",
        "--export=__table_base",
    });
    const growable = compileTable(b, optimize, "growable", &.{
        "--growable-table",
        "--export-table",
    });
    const imported = compileTable(b, optimize, "imported", &.{
        "--import-table",
    });
    const imported_growable = compileTable(b, optimize, "imported-growable", &.{
        "--import-table",
        "--growable-table",
    });
    const self_hosted = compileSelfHosted(b, optimize);
    const zero = compileZeroBase(b, optimize);
    const large = compileLargeBase(b, optimize, false);
    const large_self_hosted = compileLargeBase(b, optimize, true);

    const invoke = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "check" });
    invoke.addFileArg(normal);
    invoke.addArg("1");
    invoke.expectStdOutEqual("0\n");
    invoke.expectStdErrMatch("warning: using `--invoke`");

    const invoke_self_hosted = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "check" });
    invoke_self_hosted.addFileArg(self_hosted);
    invoke_self_hosted.addArg("1");
    invoke_self_hosted.expectStdOutEqual("0\n");
    invoke_self_hosted.expectStdErrMatch("warning: using `--invoke`");

    const invoke_zero = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "check" });
    invoke_zero.addFileArg(zero);
    invoke_zero.addArg("1");
    invoke_zero.expectStdOutEqual("0\n");
    invoke_zero.expectStdErrMatch("warning: using `--invoke`");

    const validate_growable = validate(b, growable, "growable.cwasm");
    const validate_imported = validate(b, imported, "imported.cwasm");
    const validate_imported_growable = validate(b, imported_growable, "imported-growable.cwasm");
    const validate_large = validate(b, large, "large.cwasm");
    const validate_large_self_hosted = validate(b, large_self_hosted, "large-self-hosted.cwasm");
    const check_imported = checkImportedTable(b, imported);
    const check_imported_growable = checkImportedTable(b, imported_growable);

    const overflow = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-lld",
        "-fno-entry",
        "--export=check",
        "--table-base=4294967295",
    });
    overflow.addFileArg(b.path("table.c"));
    _ = overflow.addPrefixedOutputFileArg("-femit-bin=", "overflow.wasm");
    overflow.expectExitCode(1);
    overflow.expectStdErrMatch("table base value 4294967295 leaves insufficient room for");

    const too_large = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-fno-lld",
        "-fno-entry",
        "--table-base=4294967296",
    });
    too_large.addFileArg(b.path("table.c"));
    _ = too_large.addPrefixedOutputFileArg("-femit-bin=", "too-large.wasm");
    too_large.expectExitCode(1);
    too_large.expectStdErrMatch("table base value 4294967296 exceeds maximum 4294967295");

    const run_step = b.step("run", "Run table base tests");
    run_step.dependOn(&invoke.step);
    run_step.dependOn(&invoke_self_hosted.step);
    run_step.dependOn(&invoke_zero.step);
    run_step.dependOn(&validate_growable.step);
    run_step.dependOn(&validate_imported.step);
    run_step.dependOn(&validate_imported_growable.step);
    run_step.dependOn(&validate_large.step);
    run_step.dependOn(&validate_large_self_hosted.step);
    run_step.dependOn(&check_imported.step);
    run_step.dependOn(&check_imported_growable.step);
    run_step.dependOn(&overflow.step);
    run_step.dependOn(&too_large.step);

    // Only link by default, because running needs Wasmtime.
    const link_step = b.step("link", "Link the programs without running them");
    for (run_step.dependencies.items) |run_program| {
        for (run_program.dependencies.items) |link_program| link_step.dependOn(link_program);
    }
    b.default_step = link_step;
}

fn compileLargeBase(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    self_hosted: bool,
) std.Build.LazyPath {
    const compile = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-lld",
        "-fno-entry",
        "--export=check",
        "--table-base=2147483648",
    });
    if (self_hosted) {
        compile.addArg("-fno-llvm");
        compile.addFileArg(b.path("table.zig"));
    } else {
        compile.addFileArg(b.path("table.c"));
    }
    return compile.addPrefixedOutputFileArg(
        "-femit-bin=",
        if (self_hosted) "large-self-hosted.wasm" else "large.wasm",
    );
}

fn compileZeroBase(b: *std.Build, optimize: std.builtin.OptimizeMode) std.Build.LazyPath {
    const compile = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-lld",
        "-fno-entry",
        "--export=check",
        "--table-base=0",
    });
    compile.addFileArg(b.path("table_zero.c"));
    return compile.addPrefixedOutputFileArg("-femit-bin=", "zero.wasm");
}

fn checkImportedTable(b: *std.Build, input: std.Build.LazyPath) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
    command.addFileArg(b.path("check_import_table.zig"));
    command.addArg("--");
    command.addFileArg(input);
    return command;
}

fn compileSelfHosted(b: *std.Build, optimize: std.builtin.OptimizeMode) std.Build.LazyPath {
    const compile = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-llvm",
        "-fno-lld",
        "-fno-entry",
        "--export=check",
        "--table-base=17",
    });
    compile.addFileArg(b.path("table.zig"));
    return compile.addPrefixedOutputFileArg("-femit-bin=", "self-hosted.wasm");
}

fn compileTable(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    flags: []const []const u8,
) std.Build.LazyPath {
    const compile = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-lld",
        "-fno-entry",
        "--export=check",
        "--table-base=17",
    });
    compile.addArgs(flags);
    compile.addFileArg(b.path("table.c"));
    return compile.addPrefixedOutputFileArg("-femit-bin=", b.fmt("{s}.wasm", .{name}));
}

fn validate(b: *std.Build, input: std.Build.LazyPath, name: []const u8) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{ "wasmtime", "compile", "-o" });
    _ = command.addOutputFileArg(name);
    command.addFileArg(input);
    return command;
}
