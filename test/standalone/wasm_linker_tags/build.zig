const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const link_step = b.step("link", "Link WebAssembly exception tags");
    const run_step = b.step("run", "Validate linked WebAssembly exception tags");
    b.default_step = link_step;

    const target32 = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
    });
    const target64 = b.resolveTargetQuery(.{
        .cpu_arch = .wasm64,
        .os_tag = .freestanding,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
    });

    const ref32 = addAsmObject(b, target32, optimize, "tag-ref32", "tag_ref32.s");
    const weak32a = addAsmObject(b, target32, optimize, "tag-weak32a", "tag_weak32a.s");
    const weak32b = addAsmObject(b, target32, optimize, "tag-weak32b", "tag_weak32b.s");
    const strong32 = addAsmObject(b, target32, optimize, "tag-strong32", "tag_strong32.s");
    const hidden32 = addAsmObject(b, target32, optimize, "tag-hidden32", "tag_hidden32.s");
    const mismatch32 = addAsmObject(b, target32, optimize, "tag-mismatch32", "tag_mismatch32.s");

    const weak = addNativeExecutable(b, target32, optimize, "tags-weak", &.{
        ref32,
        weak32a,
        weak32b,
    });
    weak.root_module.export_symbol_names = &.{ "use", "test_tag" };
    link_step.dependOn(&weak.step);
    addValidate(b, run_step, weak.getEmittedBin(), false);

    const strong_weak = addNativeExecutable(b, target32, optimize, "tags-strong-weak", &.{
        ref32,
        weak32a,
        strong32,
    });
    strong_weak.root_module.export_symbol_names = &.{ "use", "test_tag" };
    link_step.dependOn(&strong_weak.step);
    addValidate(b, run_step, strong_weak.getEmittedBin(), false);

    const hidden = addNativeExecutable(b, target32, optimize, "tags-hidden", &.{
        ref32,
        hidden32,
    });
    hidden.root_module.export_symbol_names = &.{"use"};
    hidden.rdynamic = true;
    link_step.dependOn(&hidden.step);
    addValidate(b, run_step, hidden.getEmittedBin(), false);

    const mismatch = addNativeExecutable(b, target32, optimize, "tags-mismatch", &.{
        ref32,
        mismatch32,
    });
    mismatch.root_module.export_symbol_names = &.{ "use", "use64" };
    mismatch.expect_errors = .{ .contains = "error: symbol 'test_tag' mismatching tag signatures" };
    mismatch.getEmittedBin().addStepDependencies(link_step);
    mismatch.getEmittedBin().addStepDependencies(run_step);

    const combined = b.addObject(.{
        .name = "tags-relocatable",
        .root_module = b.createModule(.{
            .target = target32,
            .optimize = optimize,
        }),
        .use_llvm = false,
        .use_lld = false,
    });
    combined.root_module.addObject(ref32);
    combined.root_module.addObject(strong32);
    link_step.dependOn(&combined.step);

    const relocatable = addNativeExecutable(b, target32, optimize, "tags-from-relocatable", &.{
        combined,
    });
    relocatable.root_module.export_symbol_names = &.{ "use", "test_tag" };
    link_step.dependOn(&relocatable.step);
    addValidate(b, run_step, relocatable.getEmittedBin(), false);

    const ref64 = addAsmObject(b, target64, optimize, "tag-ref64", "tag_ref64.s");
    const strong64 = addAsmObject(b, target64, optimize, "tag-strong64", "tag_strong64.s");
    const exe64 = addNativeExecutable(b, target64, optimize, "tags-wasm64", &.{
        ref64,
        strong64,
    });
    exe64.root_module.export_symbol_names = &.{ "use", "test_tag" };
    link_step.dependOn(&exe64.step);
    addValidate(b, run_step, exe64.getEmittedBin(), true);

    const missing_tag = addAsmObject(b, target32, optimize, "missing-tag", "missing_tag.s");
    const undefined_tag = addUndefinedTagExecutable(b, target32, optimize, "tags-undefined", missing_tag);
    undefined_tag.expect_errors = .{ .contains = "undefined tag: missing_tag" };
    undefined_tag.getEmittedBin().addStepDependencies(link_step);
    undefined_tag.getEmittedBin().addStepDependencies(run_step);

    const imported_tag = addUndefinedTagExecutable(b, target32, optimize, "tags-imported", missing_tag);
    imported_tag.import_symbols = true;
    link_step.dependOn(&imported_tag.step);
    addCompileValidate(b, run_step, imported_tag.getEmittedBin(), "tags-imported");
}

fn addAsmObject(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    source: []const u8,
) *std.Build.Step.Compile {
    const object = b.addObject(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = true,
    });
    object.root_module.addAssemblyFile(b.path(source));
    return object;
}

fn addNativeExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    objects: []const *std.Build.Step.Compile,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = false,
        .use_lld = false,
    });
    exe.entry = .disabled;
    for (objects) |object| exe.root_module.addObject(object);
    return exe;
}

fn addUndefinedTagExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    missing_tag: *std.Build.Step.Compile,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("undefined_tag.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = false,
        .use_lld = false,
    });
    exe.entry = .disabled;
    exe.root_module.addObject(missing_tag);
    return exe;
}

fn addValidate(
    b: *std.Build,
    run_step: *std.Build.Step,
    artifact: std.Build.LazyPath,
    memory64: bool,
) void {
    const run = if (memory64)
        b.addSystemCommand(&.{ "wasmtime", "run", "-W", "memory64=y" })
    else
        b.addSystemCommand(&.{ "wasmtime", "run" });
    run.addFileArg(artifact);
    run_step.dependOn(&run.step);
}

fn addCompileValidate(
    b: *std.Build,
    run_step: *std.Build.Step,
    artifact: std.Build.LazyPath,
    name: []const u8,
) void {
    const run = b.addSystemCommand(&.{ "wasmtime", "compile", "-o" });
    _ = run.addOutputFileArg(b.fmt("{s}.cwasm", .{name}));
    run.addFileArg(artifact);
    run_step.dependOn(&run.step);
}
