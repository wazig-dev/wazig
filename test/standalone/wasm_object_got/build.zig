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
    const run_step = b.step("run", "Run the GOT relocation test");
    run_step.dependOn(&run.step);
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
