const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    const generate = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
    generate.addFileArg(b.path("generate.zig"));
    generate.addArg("--");
    const assembly = generate.addOutputFileArg("many-locals.s");

    const compile = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-wasi",
        "-c",
    });
    compile.addFileArg(assembly);
    compile.addArg("-o");
    const object = compile.addOutputFileArg("many-locals.o");

    const link = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-wasi",
        "-O",
        @tagName(optimize),
        "-fno-lld",
        "-fno-entry",
        "--export=check",
    });
    link.addFileArg(object);
    const wasm = link.addPrefixedOutputFileArg("-femit-bin=", "many-locals.wasm");

    const run = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "check" });
    run.addFileArg(wasm);
    run.expectStdOutEqual("0\n");
    run.expectStdErrMatch("warning: using `--invoke`");

    const run_step = b.step("run", "Optimize a function with more than 50,000 input locals");
    run_step.dependOn(&run.step);

    // Only link by default, because running needs Wasmtime.
    const link_step = b.step("link", "Link the programs without running them");
    for (run_step.dependencies.items) |run_program| {
        for (run_program.dependencies.items) |link_program| link_step.dependOn(link_program);
    }
    b.default_step = link_step;
}
