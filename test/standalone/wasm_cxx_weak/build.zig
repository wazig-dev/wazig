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

        for ([_]bool{ false, true }) |override_a| {
            addAliasTest(b, run_step, target, optimize, use_lld, override_a, false);
            addAliasTest(b, run_step, target, optimize, use_lld, override_a, true);
        }
    }

    // Only link by default, because running needs Wasmtime.
    const link_step = b.step("link", "Link the programs without running them");
    for (run_step.dependencies.items) |run_program| {
        for (run_program.dependencies.items) |link_program| link_step.dependOn(link_program);
    }
    b.default_step = link_step;
}

fn addAliasTest(
    b: *std.Build,
    run_step: *std.Build.Step,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    use_lld: bool,
    override_a: bool,
    relocatable: bool,
) void {
    const name = b.fmt("alias-{s}-{s}-{s}", .{
        if (use_lld) "lld" else "own",
        if (override_a) "a" else "b",
        if (relocatable) "reloc" else "direct",
    });
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_lld = use_lld,
    });
    const override = if (override_a) "override_a.c" else "override_b.c";
    const main = if (override_a) "alias_main_a.c" else "alias_main_b.c";
    if (relocatable) {
        const obj = b.addObject(.{
            .name = b.fmt("{s}-obj", .{name}),
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
            }),
            .use_lld = false,
        });
        obj.root_module.addCSourceFiles(.{ .files = &.{ "aliases.c", override } });
        exe.root_module.addObject(obj);
        exe.root_module.addCSourceFile(.{ .file = b.path(main) });
    } else {
        exe.root_module.addCSourceFiles(.{ .files = &.{ "aliases.c", override, main } });
    }
    exe.root_module.export_symbol_names = &.{ "hook_a", "hook_b" };
    const run = b.addRunArtifact(exe);
    run_step.dependOn(&run.step);
}
