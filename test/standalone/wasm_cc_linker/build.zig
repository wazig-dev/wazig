const std = @import("std");

/// Tests the options of `zig cc` that choose the linker.
pub fn build(b: *std.Build) void {
    const link_step = b.step("link", "Link C code with each linker");
    const run_step = b.step("run", "Run the executables");
    b.default_step = link_step;

    const optimize = b.standardOptimizeOption(.{});
    const level = switch (optimize) {
        .debug => "-O0",
        .safe, .fast => "-O2",
        .small => "-Os",
    };

    // Clang does not use these options to compile, so if it gets them, -Werror makes this fail.
    for ([_][]const []const u8{
        &.{"-fuse-ld=wazig"},
        &.{"-fuse-ld=lld"},
        // As in Clang, the last one wins, and `--ld-path=` wins over `-fuse-ld=`.
        &.{ "-fuse-ld=mold", "-fuse-ld=wazig" },
        &.{ "--ld-path=/usr/bin/wasm-ld-22", "-fuse-ld=mold" },
        // .NET passes the path of this linker of the WASI SDK.
        &.{"-fuse-ld=C:\\wasi-sdk\\bin\\wasm-component-ld.exe"},
    }) |options| {
        for ([_][]const u8{ "wasm32-wasip1", "wasm32-wasip2" }) |target| {
            const cc = addCc(b, target, level, options);
            const exe = cc.addPrefixedOutputFileArg("-o", "main.wasm");
            link_step.dependOn(&cc.step);

            const run = b.addSystemCommand(&.{ "wasmtime", "run" });
            run.addFileArg(exe);
            run.expectStdOutEqual("5\n");
            run_step.dependOn(&run.step);
        }
    }

    // Which linker was used.
    expectMessage(b, run_step, "wasm32-wasip1", &.{ "-v", "-fuse-ld=lld" }, 0, "wasm-ld ");
    expectMessage(b, run_step, "wasm32-wasip1", &.{ "-flto", "-fuse-ld=wazig" }, 1, "LTO requires");

    // Clang does not accept unknown linkers for WebAssembly either, but only if it links.
    expectMessage(b, run_step, "wasm32-wasip1", &.{"-fuse-ld=mold"}, 1, "option '-fuse-ld=mold' is not supported");
    expectMessage(b, run_step, "wasm32-wasip1", &.{ "-fuse-ld=mold", "-r" }, 1, "option '-fuse-ld=mold' is not supported");
    const compile = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", "wasm32-wasip1", "-Werror", "-fuse-ld=mold", "-c" });
    compile.addFileArg(b.path("add.c"));
    _ = compile.addPrefixedOutputFileArg("-o", "add.o");
    compile.expectStdErrEqual("");
    compile.expectExitCode(0);
    run_step.dependOn(&compile.step);

    // For native targets, build systems ask for linkers that we do not have.
    expectMessage(b, run_step, "x86_64-linux-musl", &.{"-fuse-ld=mold"}, 0, "'-fuse-ld=mold' has no effect");
    expectMessage(b, run_step, "aarch64-macos", &.{"-fuse-ld=lld"}, 0, "'-fuse-ld=lld' has no effect");
}

fn addCc(b: *std.Build, target: []const u8, level: []const u8, options: []const []const u8) *std.Build.Step.Run {
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", target, level, "-Werror" });
    cc.addArgs(options);
    cc.addFileArg(b.path("main.c"));
    cc.addFileArg(b.path("add.c"));
    return cc;
}

fn expectMessage(
    b: *std.Build,
    step: *std.Build.Step,
    target: []const u8,
    options: []const []const u8,
    exit_code: u8,
    message: []const u8,
) void {
    const cc = addCc(b, target, "-O0", options);
    _ = cc.addPrefixedOutputFileArg("-o", "main");
    cc.expectExitCode(exit_code);
    cc.expectStdErrMatch(message);
    step.dependOn(&cc.step);
}
