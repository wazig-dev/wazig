const std = @import("std");

pub fn build(b: *std.Build) void {
    const normal = compileTable(b, "normal", &.{
        "--export-table",
        "--export=__table_base",
    });
    const growable = compileTable(b, "growable", &.{
        "--growable-table",
        "--export-table",
    });
    const imported = compileTable(b, "imported", &.{
        "--import-table",
        "--export-table",
    });
    const imported_growable = compileTable(b, "imported-growable", &.{
        "--import-table",
        "--growable-table",
        "--export-table",
    });

    const invoke = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "check" });
    invoke.addFileArg(normal);
    invoke.addArg("1");
    invoke.expectStdOutEqual("0\n");
    invoke.expectStdErrMatch("warning: using `--invoke`");

    const validate_growable = validate(b, growable, "growable.cwasm");
    const validate_imported = validate(b, imported, "imported.cwasm");
    const validate_imported_growable = validate(b, imported_growable, "imported-growable.cwasm");

    const overflow = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        "ReleaseFast",
        "-fno-lld",
        "-fno-entry",
        "--export=check",
        "--table-base=4294967295",
    });
    overflow.addFileArg(b.path("table.c"));
    _ = overflow.addPrefixedOutputFileArg("-femit-bin=", "overflow.wasm");
    overflow.expectExitCode(1);
    overflow.expectStdErrMatch("table base value 4294967295 leaves insufficient room for 2 function(s)");

    const run_step = b.step("run", "Run table base tests");
    run_step.dependOn(&invoke.step);
    run_step.dependOn(&validate_growable.step);
    run_step.dependOn(&validate_imported.step);
    run_step.dependOn(&validate_imported_growable.step);
    run_step.dependOn(&overflow.step);
    b.default_step = run_step;
}

fn compileTable(b: *std.Build, name: []const u8, flags: []const []const u8) std.Build.LazyPath {
    const compile = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        "ReleaseFast",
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
