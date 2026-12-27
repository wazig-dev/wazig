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

    const run_step = b.step("run", "Run the GOT relocation test");
    run_step.dependOn(&run.step);
    run_step.dependOn(&run_self_hosted.step);
    b.default_step = run_step;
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
