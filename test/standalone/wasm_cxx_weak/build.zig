const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
    });

    const run_step = b.step("run", "Run weak C++ symbol tests with both WebAssembly linkers");
    for ([_]bool{ false, true }) |use_lld| {
        const exe = b.addExecutable(.{
            .name = if (use_lld) "cxx-weak-lld" else "cxx-weak-own",
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .link_libcpp = true,
            }),
            .use_lld = use_lld,
        });
        exe.root_module.addCSourceFiles(.{
            .files = &.{ "a.cpp", "b.cpp" },
            .flags = &.{ "-fwasm-exceptions", "-ffunction-sections", "-fdata-sections" },
        });
        exe.root_module.export_symbol_names = &.{"__cpp_exception"};
        const run = b.addRunArtifact(exe);
        run_step.dependOn(&run.step);
    }

    // Only link by default, because running needs Wasmtime.
    const link_step = b.step("link", "Link the programs without running them");
    for (run_step.dependencies.items) |run_program| {
        for (run_program.dependencies.items) |link_program| link_step.dependOn(link_program);
    }
    b.default_step = link_step;
}
