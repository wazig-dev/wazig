const std = @import("std");

pub fn add(b: *std.Build, optimize: std.builtin.OptimizeMode, run_step: *std.Build.Step) void {
    const tls_cpu = "-mcpu=generic+atomics+bulk_memory";
    const export_data = compileObject(b, "export_data.c", &.{});
    const export_tls = compileObject(b, "export_tls.c", &.{tls_cpu});
    const synthetic_data = compileObject(b, "synthetic_data.c", &.{});
    const dso_handle = compileObject(b, "dso_handle.c", &.{});

    const Case = struct { name: []const u8, inputs: []const std.Build.LazyPath, args: []const []const u8 };

    // Exported variables, whose addresses are read by another module.
    const variables: []const []const u8 = &.{ "variable", "constant", "zero", "__data_end" };
    for ([_]Case{
        .{ .name = "lld", .inputs = &.{export_data}, .args = &.{"-flld"} },
        .{ .name = "own", .inputs = &.{export_data}, .args = &.{"-fno-lld"} },
        .{
            .name = "own-zig",
            .inputs = &.{ b.path("synthetic_data.zig"), export_data },
            .args = &.{ "-fno-lld", "-fno-llvm" },
        },
    }) |case| {
        const module = link(b, optimize, b.fmt("export-data-{s}.wasm", .{case.name}), case.inputs, case.args, variables);
        run_step.dependOn(&check(b, b.path("export_data.wat"), module, "78\n").step);
    }
    for ([_][]const u8{ "-flld", "-fno-lld" }) |linker| {
        const module = link(b, optimize, "export-tls.wasm", &.{export_tls}, &.{ linker, tls_cpu }, &.{ "first", "second" });
        run_step.dependOn(&check(b, b.path("export_tls.wat"), module, "1\n").step);
    }

    // Symbols that the linker defines, with the stack below and above the data.
    for ([_]Case{
        .{ .name = "lld", .inputs = &.{synthetic_data}, .args = &.{"-flld"} },
        .{ .name = "own", .inputs = &.{synthetic_data}, .args = &.{"-fno-lld"} },
        .{ .name = "own-base", .inputs = &.{synthetic_data}, .args = &.{ "-fno-lld", "--global-base=1024" } },
        .{ .name = "own-zig", .inputs = &.{b.path("synthetic_data.zig")}, .args = &.{ "-fno-lld", "-fno-llvm" } },
    }) |case| {
        const module = link(b, optimize, b.fmt("synthetic-data-{s}.wasm", .{case.name}), case.inputs, case.args, &.{});
        run_step.dependOn(&check(b, module, null, "0\n").step);
    }

    // LLD must find the names of tags and errors in an object of the self-hosted backend.
    const names_command = b.addSystemCommand(&.{ b.graph.zig_exe, "build-obj", "-target", "wasm32-freestanding", "-fno-llvm" });
    names_command.addFileArg(b.path("names.zig"));
    const names_object = names_command.addPrefixedOutputFileArg("-femit-bin=", "names.o");
    for ([_][]const u8{ "-flld", "-fno-lld" }) |linker| {
        const module = link(b, optimize, "names.wasm", &.{names_object}, &.{linker}, &.{});
        run_step.dependOn(&check(b, module, null, "0\n").step);
    }

    // A definition in Zig code wins.
    const own_handle = link(
        b,
        optimize,
        "own-dso-handle.wasm",
        &.{ b.path("dso_handle.zig"), dso_handle },
        &.{ "-fno-lld", "-fno-llvm" },
        &.{},
    );
    run_step.dependOn(&check(b, own_handle, null, "7\n").step);
}

fn compileObject(b: *std.Build, source: []const u8, args: []const []const u8) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-freestanding", "-O2", "-c" });
    command.addArgs(args);
    command.addFileArg(b.path(source));
    command.addArg("-o");
    return command.addOutputFileArg(b.fmt("{s}.o", .{source}));
}

fn link(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    inputs: []const std.Build.LazyPath,
    args: []const []const u8,
    exports: []const []const u8,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-entry",
        "-rdynamic",
    });
    for (inputs) |input| command.addFileArg(input);
    command.addArgs(args);
    for (exports) |symbol| command.addArg(b.fmt("--export={s}", .{symbol}));
    return command.addPrefixedOutputFileArg("-femit-bin=", name);
}

/// Calls the function `check` of a module that can import from another one, `data`.
fn check(
    b: *std.Build,
    module: std.Build.LazyPath,
    data: ?std.Build.LazyPath,
    expected: []const u8,
) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "check" });
    if (data) |path| {
        command.addArg("--preload");
        command.addPrefixedFileArg("data=", path);
    }
    command.addFileArg(module);
    command.expectStdOutEqual(expected);
    command.expectStdErrMatch("warning: using `--invoke`");
    return command;
}
