const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });

    const compile_object = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-wasi",
        "-O2",
        "-Xclang",
        "-mrelocation-model",
        "-Xclang",
        "pic",
        "-c",
    });
    compile_object.addFileArg(b.path("got.c"));
    compile_object.addArg("-o");
    const object = compile_object.addOutputFileArg("got.o");
    const mutable_pic = compilePicObject(b, b.path("pic_mutable.c"), "pic-mutable.o");
    const zig_got_get = compilePicObject(b, b.path("zig_got_get.c"), "zig-got-get.o");
    const zig_got_data = compileObject(b, b.path("zig_got_data.c"), "zig-got-data.o");
    const zig_export_get = compilePicObject(b, b.path("zig_export_get.c"), "zig-export-get.o");
    const undefined_data = compileObject(b, b.path("undefined_data.c"), "undefined-data.o");
    const undefined_data_pic = compilePicObject(b, b.path("undefined_data.c"), "undefined-data-pic.o");
    const weak_got = compileObject(b, b.path("weak_got.s"), "weak-got.o");
    const weak_strong = compileObject(b, b.path("weak_strong.c"), "weak-strong.o");
    const weak_main = compileObject(b, b.path("weak_main.c"), "weak-main.o");

    const compile_assembly = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-wasi",
        "-c",
    });
    compile_assembly.addFileArg(b.path("pic_immutable.s"));
    compile_assembly.addArg("-o");
    const immutable_pic = compile_assembly.addOutputFileArg("pic-immutable.o");

    const exe = b.addExecutable(.{
        .name = "wasm-object-got",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_lld = false,
    });
    exe.root_module.addObjectFile(object);
    exe.root_module.addObjectFile(mutable_pic);
    exe.root_module.addObjectFile(immutable_pic);
    exe.root_module.addCSourceFile(.{ .file = b.path("main.c") });

    const run = b.addRunArtifact(exe);
    const self_hosted = linkSelfHostedGot(b, optimize, zig_got_get, zig_got_data);
    const run_self_hosted = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_self_hosted.addFileArg(self_hosted);

    const zig_export = linkSelfHostedDataExport(b, optimize, zig_export_get);
    const run_zig_export = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_zig_export.addFileArg(zig_export);

    const missing = linkUndefinedData(b, optimize, undefined_data, "missing.wasm");
    const missing_pic = linkUndefinedData(b, optimize, undefined_data_pic, "missing-pic.wasm");
    const run_missing = invokeMissingAddress(b, missing);
    const run_missing_pic = invokeMissingAddress(b, missing_pic);
    const weak = linkWeakGot(b, optimize, weak_got, weak_strong, weak_main);
    const run_weak = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_weak.addFileArg(weak);

    const run_step = b.step("run", "Run the GOT relocation test");
    run_step.dependOn(&run.step);
    run_step.dependOn(&run_self_hosted.step);
    run_step.dependOn(&run_zig_export.step);
    run_step.dependOn(&run_missing.step);
    run_step.dependOn(&run_missing_pic.step);
    run_step.dependOn(&run_weak.step);
    b.default_step = run_step;
}

fn linkWeakGot(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    weak: std.Build.LazyPath,
    strong: std.Build.LazyPath,
    main: std.Build.LazyPath,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-wasi",
        "-O",
        @tagName(optimize),
        "-fno-lld",
    });
    command.addFileArg(weak);
    command.addFileArg(strong);
    command.addFileArg(main);
    command.addArg("-lc");
    return command.addPrefixedOutputFileArg("-femit-bin=", "weak-got.wasm");
}

fn linkSelfHostedDataExport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    get_object: std.Build.LazyPath,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-wasi",
        "-O",
        @tagName(optimize),
        "-fno-llvm",
        "-fno-lld",
    });
    command.addFileArg(b.path("zig_export.zig"));
    command.addFileArg(get_object);
    command.addArg("-lc");
    return command.addPrefixedOutputFileArg("-femit-bin=", "zig-export.wasm");
}

fn linkUndefinedData(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
    name: []const u8,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-lld",
        "-fno-entry",
        "--import-symbols",
        "--export=missing_address",
    });
    command.addFileArg(object);
    return command.addPrefixedOutputFileArg("-femit-bin=", name);
}

fn invokeMissingAddress(b: *std.Build, wasm: std.Build.LazyPath) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "missing_address" });
    command.addFileArg(wasm);
    command.expectStdOutEqual("0\n");
    command.expectStdErrMatch("warning: using `--invoke`");
    return command;
}

fn compilePicObject(b: *std.Build, source: std.Build.LazyPath, name: []const u8) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-wasi",
        "-O2",
        "-Xclang",
        "-mrelocation-model",
        "-Xclang",
        "pic",
        "-c",
    });
    command.addFileArg(source);
    command.addArg("-o");
    return command.addOutputFileArg(name);
}

fn compileObject(b: *std.Build, source: std.Build.LazyPath, name: []const u8) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-wasi",
        "-O2",
        "-c",
    });
    command.addFileArg(source);
    command.addArg("-o");
    return command.addOutputFileArg(name);
}

fn linkSelfHostedGot(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    get_object: std.Build.LazyPath,
    data_object: std.Build.LazyPath,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-wasi",
        "-O",
        @tagName(optimize),
        "-fno-llvm",
        "-fno-lld",
    });
    command.addFileArg(b.path("zig_got.zig"));
    command.addFileArg(get_object);
    command.addFileArg(data_object);
    command.addArg("-lc");
    return command.addPrefixedOutputFileArg("-femit-bin=", "zig-got.wasm");
}
