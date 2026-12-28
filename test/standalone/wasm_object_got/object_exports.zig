const std = @import("std");

pub fn add(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    run_step: *std.Build.Step,
    link_step: *std.Build.Step,
) void {
    for ([_][]const u8{ "wasm32-freestanding", "wasm64-freestanding" }) |target| {
        const first = buildObject(b, target, optimize, b.path("calc_exports.zig"), &.{"-fno-llvm"}, b.fmt("calc-{s}.o", .{target}));
        const second = buildObject(b, target, optimize, first, &.{}, b.fmt("calc-{s}-reloc.o", .{target}));
        const final = linkObject(
            b,
            target,
            optimize,
            second,
            &.{ "-flld", "-fno-entry" },
            b.fmt("calc-{s}.wasm", .{target}),
        );
        link_step.dependOn(&checkExports(b, final, &.{ "function:add", "function:mul" }).step);
    }

    const two_names = linkObject(
        b,
        "wasm32-freestanding",
        optimize,
        buildObject(b, "wasm32-freestanding", optimize, b.path("two_export_names.zig"), &.{"-fno-llvm"}, "two-names.o"),
        &.{ "-flld", "-fno-entry" },
        "two-names.wasm",
    );
    run_step.dependOn(&invokeI32(b, two_names, "one", &.{}, "7\n").step);
    run_step.dependOn(&invokeI32(b, two_names, "two", &.{}, "7\n").step);

    const extern_uses = linkObjects(
        b,
        "wasm32-freestanding",
        optimize,
        &.{
            b.path("zig_extern_uses.zig"),
            compileC(b, optimize, b.path("zig_extern_uses.c"), "zig-extern-uses.o", &.{}),
        },
        &.{ "-fno-llvm", "-fno-lld", "-fno-entry", "--import-symbols" },
        "zig-extern-uses.wasm",
    );
    for ([_][]const u8{ "used_twice", "used_in_c" }) |name| {
        const check_import = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
        check_import.addFileArg(b.path("check_function_import.zig"));
        check_import.addArg("--");
        check_import.addFileArg(extern_uses);
        check_import.addArgs(&.{ "env", name });
        link_step.dependOn(&check_import.step);
    }

    for ([_][]const u8{ "memory_export.c", "memory_export.zig" }) |source| {
        const memory_export = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "build-exe",
            "-target",
            "wasm32-freestanding",
            b.fmt("-O{s}", .{@tagName(optimize)}),
            "-fno-lld",
            "-fno-entry",
        });
        if (std.mem.endsWith(u8, source, ".zig")) memory_export.addArg("-fno-llvm");
        memory_export.addFileArg(b.path(source));
        _ = memory_export.addPrefixedOutputFileArg("-femit-bin=", "memory-export.wasm");
        memory_export.expectExitCode(1);
        memory_export.expectStdErrMatch("export name 'memory' is used by a function and by the memory");
        link_step.dependOn(&memory_export.step);
    }

    const inline_a = compileCpp(b, optimize, b.path("inline_export_a.cpp"), "inline-export-a.o");
    const inline_b = compileCpp(b, optimize, b.path("inline_export_b.cpp"), "inline-export-b.o");
    const inline_reloc = buildObjects(
        b,
        "wasm32-freestanding",
        optimize,
        &.{ inline_a, inline_b },
        &.{"-fno-lld"},
        "inline-export-reloc.o",
    );
    const inline_final = linkObject(
        b,
        "wasm32-freestanding",
        optimize,
        inline_reloc,
        &.{ "-flld", "-fno-entry" },
        "inline-export.wasm",
    );
    link_step.dependOn(&checkExports(b, inline_final, &.{"function:inl"}).step);
    run_step.dependOn(&invokeI32(b, inline_final, "inl", &.{}, "7\n").step);

    const weak_export = compileC(b, optimize, b.path("weak_export_name.c"), "weak-export-name.o", &.{});
    const strong_export = compileC(b, optimize, b.path("strong_export_name.c"), "strong-export-name.o", &.{});
    const weak_override = linkObjects(
        b,
        "wasm32-freestanding",
        optimize,
        &.{ weak_export, strong_export },
        &.{ "-fno-lld", "-fno-entry" },
        "weak-export-override.wasm",
    );
    link_step.dependOn(&checkExports(b, weak_override, &.{"!function:wk"}).step);

    const strong_zig_export = compileC(
        b,
        optimize,
        b.path("strong_zig_export_name.c"),
        "strong-zig-export-name.o",
        &.{},
    );
    const zig_weak_override = linkZigWeakExport(b, optimize, strong_zig_export);
    link_step.dependOn(&checkExports(b, zig_weak_override, &.{"!function:zig_wk"}).step);

    for ([_]std.builtin.OptimizeMode{ .Debug, .ReleaseSmall }) |mode| {
        const area_object = compileCpp(b, mode, b.path("area_export.cpp"), b.fmt("area-{s}.o", .{@tagName(mode)}));
        const area_wasm = linkObject(
            b,
            "wasm32-freestanding",
            mode,
            area_object,
            &.{ "-fno-lld", "-fno-entry" },
            b.fmt("area-{s}.wasm", .{@tagName(mode)}),
        );
        run_step.dependOn(&invokeI32(b, area_wasm, "area", &.{ "2", "3" }, "7\n").step);
        run_step.dependOn(&invokeI32(b, area_wasm, "call_area", &.{ "2", "3" }, "6\n").step);
    }

    const weak_call = compileC(b, optimize, b.path("weak_export_call.c"), "weak-export-call.o", &.{});
    const weak_call_wasm = linkObject(
        b,
        "wasm32-freestanding",
        optimize,
        weak_call,
        &.{ "-fno-lld", "-fno-entry" },
        "weak-export-call.wasm",
    );
    run_step.dependOn(&invokeI32(b, weak_call_wasm, "opt", &.{}, "0\n").step);

    const memcpy_object = compileC(
        b,
        optimize,
        b.path("memcpy_export.c"),
        "memcpy-export.o",
        &.{},
    );
    const memcpy_wasm = linkObject(
        b,
        "wasm32-freestanding",
        optimize,
        memcpy_object,
        &.{ "-fno-lld", "-fno-entry" },
        "memcpy-export.wasm",
    );
    link_step.dependOn(&checkExports(b, memcpy_wasm, &.{"function:memcpy"}).step);
    run_step.dependOn(&invokeI32(b, memcpy_wasm, "memcpy", &.{"4"}, "5\n").step);

    const named_object = compileC(b, optimize, b.path("named_entry.c"), "named-entry.o", &.{});
    const entry = linkObject(
        b,
        "wasm32-freestanding",
        optimize,
        named_object,
        &.{ "-fno-lld", "-fentry=wasm_add" },
        "named-entry.wasm",
    );
    const explicit = linkObject(
        b,
        "wasm32-freestanding",
        optimize,
        named_object,
        &.{ "-fno-lld", "-fno-entry", "--export=wasm_add" },
        "named-explicit.wasm",
    );
    const dynamic = linkObject(
        b,
        "wasm32-freestanding",
        optimize,
        named_object,
        &.{ "-fno-lld", "-fno-entry", "-rdynamic" },
        "named-rdynamic.wasm",
    );
    for ([_]std.Build.LazyPath{ entry, explicit, dynamic }) |output| {
        link_step.dependOn(&checkExports(b, output, &.{ "function:api", "!function:wasm_add" }).step);
    }

    const duplicate_a = compileC(b, optimize, b.path("duplicate_name_a.c"), "duplicate-name-a.o", &.{});
    const duplicate_b = compileC(b, optimize, b.path("duplicate_name_b.c"), "duplicate-name-b.o", &.{});
    link_step.dependOn(&expectDuplicateExportError(b, optimize, &.{ duplicate_a, duplicate_b }, false).step);
    link_step.dependOn(&expectDuplicateExportError(
        b,
        optimize,
        &.{ b.path("duplicate_name_a.c"), b.path("duplicate_name_b.c") },
        true,
    ).step);
}

fn buildObject(
    b: *std.Build,
    target: []const u8,
    optimize: std.builtin.OptimizeMode,
    input: std.Build.LazyPath,
    extra: []const []const u8,
    name: []const u8,
) std.Build.LazyPath {
    return buildObjects(b, target, optimize, &.{input}, extra, name);
}

fn buildObjects(
    b: *std.Build,
    target: []const u8,
    optimize: std.builtin.OptimizeMode,
    inputs: []const std.Build.LazyPath,
    extra: []const []const u8,
    name: []const u8,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-obj",
        "-target",
        target,
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-lld",
    });
    command.addArgs(extra);
    for (inputs) |input| command.addFileArg(input);
    return command.addPrefixedOutputFileArg("-femit-bin=", name);
}

fn compileC(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    source: std.Build.LazyPath,
    name: []const u8,
    extra: []const []const u8,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-freestanding",
        clangOptimizeArg(optimize),
        "-c",
    });
    command.addArgs(extra);
    command.addFileArg(source);
    command.addArg("-o");
    return command.addOutputFileArg(name);
}

fn compileCpp(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    source: std.Build.LazyPath,
    name: []const u8,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-freestanding",
        clangOptimizeArg(optimize),
        "-c",
    });
    command.addFileArg(source);
    command.addArg("-o");
    return command.addOutputFileArg(name);
}

fn clangOptimizeArg(optimize: std.builtin.OptimizeMode) []const u8 {
    return switch (optimize) {
        .Debug => "-O0",
        .ReleaseSafe, .ReleaseFast => "-O2",
        .ReleaseSmall => "-Oz",
    };
}

fn linkObject(
    b: *std.Build,
    target: []const u8,
    optimize: std.builtin.OptimizeMode,
    input: std.Build.LazyPath,
    extra: []const []const u8,
    name: []const u8,
) std.Build.LazyPath {
    return linkObjects(b, target, optimize, &.{input}, extra, name);
}

fn linkObjects(
    b: *std.Build,
    target: []const u8,
    optimize: std.builtin.OptimizeMode,
    inputs: []const std.Build.LazyPath,
    extra: []const []const u8,
    name: []const u8,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        target,
        b.fmt("-O{s}", .{@tagName(optimize)}),
    });
    command.addArgs(extra);
    for (inputs) |input| command.addFileArg(input);
    return command.addPrefixedOutputFileArg("-femit-bin=", name);
}

fn linkZigWeakExport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    strong: std.Build.LazyPath,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-llvm",
        "-fno-lld",
        "-fno-entry",
    });
    command.addFileArg(b.path("weak_zig_export_name.zig"));
    command.addFileArg(strong);
    return command.addPrefixedOutputFileArg("-femit-bin=", "weak-zig-export-name.wasm");
}

fn checkExports(
    b: *std.Build,
    wasm: std.Build.LazyPath,
    expected: []const []const u8,
) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
    command.addFileArg(b.path("check_exports.zig"));
    command.addArg("--");
    command.addFileArg(wasm);
    command.addArgs(expected);
    return command;
}

fn invokeI32(
    b: *std.Build,
    wasm: std.Build.LazyPath,
    name: []const u8,
    args: []const []const u8,
    expected: []const u8,
) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", name });
    command.addFileArg(wasm);
    command.addArgs(args);
    command.expectStdOutEqual(expected);
    command.expectStdErrMatch("warning: using `--invoke`");
    return command;
}

fn expectDuplicateExportError(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    inputs: []const std.Build.LazyPath,
    compile_sources: bool,
) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-lld",
        "-fno-entry",
    });
    for (inputs) |input| command.addFileArg(input);
    _ = command.addPrefixedOutputFileArg(
        "-femit-bin=",
        if (compile_sources) "duplicate-source.wasm" else "duplicate-object.wasm",
    );
    command.expectExitCode(1);
    command.expectStdErrMatch("symbol collision: dup");
    return command;
}
