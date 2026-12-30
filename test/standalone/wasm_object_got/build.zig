const std = @import("std");
const data_symbols = @import("data_symbols.zig");
const object_exports = @import("object_exports.zig");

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
    const tls_got = compileObject(b, b.path("tls_got.s"), "tls-got.o");
    const tls_data = compileTlsObject(b, b.path("tls_data.c"), "tls-data.o");
    const weak_undefined = compileObject(b, b.path("weak_undefined.c"), "weak-undefined.o");
    const weak_undefined_pic = compilePicObject(b, b.path("weak_undefined.c"), "weak-undefined-pic.o");
    const weak_data_first = compileObject(b, b.path("weak_data_first.c"), "weak-data-first.o");
    const weak_data_second = compileObject(b, b.path("weak_data_second.c"), "weak-data-second.o");
    const strong_data = compileObject(b, b.path("strong_data.c"), "strong-data.o");
    const weak_undefined_ref = compileObject(b, b.path("weak_undefined_ref.c"), "weak-undefined-ref.o");
    const strong_undefined_ref = compileObject(b, b.path("strong_undefined_ref.c"), "strong-undefined-ref.o");
    const zig_weak_refs = compileObject(b, b.path("zig_weak_refs.c"), "zig-weak-refs.o");
    const weak_call_ctors = compileObject(b, b.path("weak_call_ctors.c"), "weak-call-ctors.o");
    const weak_data_definer = compileObject(b, b.path("zig_data_definer.c"), "zig-data-definer.o");
    const weak_data_definer_pic = compilePicObject(b, b.path("zig_data_definer.c"), "zig-data-definer-pic.o");
    const weak_data_user = compileObject(b, b.path("zig_data_user.c"), "zig-data-user.o");
    const export_name_object = compileFreestandingObject(b, b.path("export_name.c"), "export-name.o");
    const export_name_direct = linkExportName(b, optimize, export_name_object, false);
    const export_name_relocatable = linkExportName(b, optimize, export_name_object, true);
    const export_name_relocatable_lld = linkExportNameRelocatableLld(b, optimize, export_name_object);
    const check_export_name_direct = checkExports(b, export_name_direct, &.{
        "function:add",
        "function:static_api",
        "!function:wasm_add",
        "!function:static_impl",
    });
    const check_export_name_relocatable = checkExports(b, export_name_relocatable, &.{
        "function:add",
        "function:static_api",
        "!function:wasm_add",
        "!function:static_impl",
    });
    const check_export_name_relocatable_lld = checkExports(b, export_name_relocatable_lld, &.{
        "function:add",
        "!function:wasm_add",
    });
    const run_export_name_direct = invokeI32(b, export_name_direct, "add", &.{ "3", "4" }, "700\n");
    const run_export_name_relocatable = invokeI32(b, export_name_relocatable, "add", &.{ "3", "4" }, "700\n");
    const run_export_name_relocatable_lld = invokeI32(
        b,
        export_name_relocatable_lld,
        "add",
        &.{ "3", "4" },
        "700\n",
    );
    const run_static_export = invokeI32(b, export_name_direct, "static_api", &.{}, "23\n");
    const duplicate_a = compileFreestandingObject(b, b.path("duplicate_export_a.c"), "duplicate-export-a.o");
    const duplicate_b = compileFreestandingObject(b, b.path("duplicate_export_b.c"), "duplicate-export-b.o");
    const duplicate_export_error = linkDuplicateExport(b, optimize, duplicate_a, duplicate_b);
    const stat_export_object = compileObject(b, b.path("stat_export.c"), "stat-export.o");
    const stat_export = linkDynamicStatExport(b, optimize, stat_export_object);
    const check_stat_export = checkExports(b, stat_export, &.{
        "function:stat",
        "!function:exported_stat",
    });
    const component_p2 = linkExportNameComponent(b, optimize, .wasip2, .own);
    const component_p3 = linkExportNameComponent(b, optimize, .wasip3, .own);
    const run_component_p2 = invokeComponent(b, component_p2, .wasip2);
    const run_component_p3 = invokeComponent(b, component_p3, .wasip3);
    const rdynamic_direct = linkRdynamicExport(b, optimize, .direct);
    const rdynamic_object = linkRdynamicExport(b, optimize, .object);
    const rdynamic_library = linkRdynamicExport(b, optimize, .library);
    const check_rdynamic_direct = checkExports(b, rdynamic_direct, &.{"function:go"});
    const check_rdynamic_object = checkExports(b, rdynamic_object, &.{"function:go"});
    const check_rdynamic_library = checkExports(b, rdynamic_library, &.{"function:go"});
    // Like `wasm-ld`, `-rdynamic` does not link members that nothing needs.
    const rdynamic_unneeded = linkRdynamicExport(b, optimize, .unneeded_library);
    const check_rdynamic_unneeded = checkExports(b, rdynamic_unneeded, &.{"!function:go"});
    const run_rdynamic_direct = invokeI32(b, rdynamic_direct, "go", &.{}, "77\n");
    const run_rdynamic_object = invokeI32(b, rdynamic_object, "go", &.{}, "77\n");
    const run_rdynamic_library = invokeI32(b, rdynamic_library, "go", &.{}, "77\n");
    const self_hosted_import_object = compileSelfHostedImport(b, optimize, .object);
    const self_hosted_import_direct = linkSelfHostedImport(b, optimize, self_hosted_import_object, false, false);
    const self_hosted_import_relocatable = linkSelfHostedImport(b, optimize, self_hosted_import_object, true, false);
    const self_hosted_import_lld = linkSelfHostedImport(b, optimize, self_hosted_import_object, false, true);
    const self_hosted_import_library = compileSelfHostedImport(b, optimize, .library);
    const self_hosted_import_archive = linkSelfHostedImport(b, optimize, self_hosted_import_library, false, false);
    const check_self_hosted_import = checkFunctionImportNamed(b, self_hosted_import_direct, "env", "host_a");
    const check_self_hosted_import_relocatable = checkFunctionImportNamed(
        b,
        self_hosted_import_relocatable,
        "env",
        "host_a",
    );
    const check_self_hosted_import_lld = checkFunctionImportNamed(b, self_hosted_import_lld, "env", "host_a");
    const check_self_hosted_import_archive = checkFunctionImportNamed(
        b,
        self_hosted_import_archive,
        "env",
        "host_a",
    );
    const strong_zig_data = compileFreestandingObject(b, b.path("strong_zig_data.c"), "strong-zig-data.o");
    const weak_zig_data = linkWeakZigDataExport(b, optimize, strong_zig_data);
    const check_weak_zig_data = checkExports(b, weak_zig_data, &.{"global:wv"});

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
    const run_tls_got = runTlsGot(b, optimize, tls_got, tls_data);
    const run_tls_threads = runTlsThreads(b, optimize, tls_got);
    const weak_undefined_wasm = linkWeakUndefined(b, optimize, weak_undefined);
    const run_weak_data = invokeWeakUndefined(b, weak_undefined_wasm, "data_address", false);
    const run_weak_function = invokeWeakUndefined(b, weak_undefined_wasm, "function_address", false);
    const run_weak_call = invokeWeakUndefined(b, weak_undefined_wasm, "call_weak", true);
    const weak_undefined_pic_wasm = linkWeakUndefined(b, optimize, weak_undefined_pic);
    const run_weak_data_pic = invokeWeakUndefined(b, weak_undefined_pic_wasm, "data_address", false);
    const run_weak_function_pic = invokeWeakUndefined(b, weak_undefined_pic_wasm, "function_address", false);
    const run_weak_call_pic = invokeWeakUndefined(b, weak_undefined_pic_wasm, "call_weak", true);
    const weak_first = linkSelfHostedWeakData(
        b,
        optimize,
        b.path("zig_weak_first.zig"),
        weak_data_first,
        weak_data_second,
        "weak-data-first.wasm",
    );
    const strong_override = linkSelfHostedWeakData(
        b,
        optimize,
        b.path("zig_strong_override.zig"),
        weak_data_first,
        strong_data,
        "strong-data-override.wasm",
    );
    const run_weak_first = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_weak_first.addFileArg(weak_first);
    const run_strong_override = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_strong_override.addFileArg(strong_override);
    const weak_then_strong_error = linkMixedUndefined(
        b,
        optimize,
        weak_undefined_ref,
        strong_undefined_ref,
        "weak-then-strong.wasm",
    );
    const strong_then_weak_error = linkMixedUndefined(
        b,
        optimize,
        strong_undefined_ref,
        weak_undefined_ref,
        "strong-then-weak.wasm",
    );
    const imported = linkMixedUndefinedImport(
        b,
        optimize,
        weak_undefined_ref,
        strong_undefined_ref,
        "mixed-import.wasm",
    );
    const check_import = checkFunctionImport(b, imported);
    const explicit_import = compileObject(b, b.path("explicit_import.c"), "explicit-import.o");
    const check_explicit_import = checkFunctionImport(b, linkExplicitImport(b, optimize, explicit_import));
    const zig_weak_export = linkWeakZigExport(b, optimize, zig_weak_refs, false);
    const zig_weak_export_incremental = linkWeakZigExport(b, optimize, zig_weak_refs, true);
    const run_zig_weak_export = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_zig_weak_export.addFileArg(zig_weak_export);
    const run_zig_weak_export_incremental = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_zig_weak_export_incremental.addFileArg(zig_weak_export_incremental);
    const zig_strong_missing = linkStrongZigMissing(b, optimize, zig_weak_refs);
    const zig_strong_import = linkStrongZigImport(b, optimize, zig_weak_refs);
    const check_zig_strong_import = checkFunctionImport(b, zig_strong_import);
    const zig_strong_function = linkStrongZigFunction(b, optimize, zig_weak_refs);
    const check_zig_strong_function = checkFunctionImport(b, zig_strong_function);
    const weak_call_ctors_wasm = linkWeakCallCtors(b, optimize, weak_call_ctors);
    const run_weak_call_ctors = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "check" });
    run_weak_call_ctors.addFileArg(weak_call_ctors_wasm);
    run_weak_call_ctors.expectStdOutEqual("0\n");
    run_weak_call_ctors.expectStdErrMatch("warning: using `--invoke`");
    const zig_data_export = linkZigDataWinner(
        b,
        optimize,
        weak_data_definer,
        weak_data_user,
        "zig-data-winner.wasm",
    );
    const zig_data_export_pic = linkZigDataWinner(
        b,
        optimize,
        weak_data_definer_pic,
        weak_data_user,
        "zig-data-winner-pic.wasm",
    );
    const run_zig_data_export = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_zig_data_export.addFileArg(zig_data_export);
    const run_zig_data_export_pic = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_zig_data_export_pic.addFileArg(zig_data_export_pic);

    const run_step = b.step("run", "Run the GOT relocation test");
    run_step.dependOn(&run.step);
    run_step.dependOn(&run_self_hosted.step);
    run_step.dependOn(&run_zig_export.step);
    run_step.dependOn(&run_missing.step);
    run_step.dependOn(&run_missing_pic.step);
    run_step.dependOn(&run_weak.step);
    run_step.dependOn(&run_tls_got.step);
    run_step.dependOn(&run_tls_threads.step);
    for ([_]bool{ false, true }) |use_llvm| run_step.dependOn(&runWeakExports(b, optimize, use_llvm).step);
    run_step.dependOn(&run_weak_data.step);
    run_step.dependOn(&run_weak_function.step);
    run_step.dependOn(&run_weak_call.step);
    run_step.dependOn(&run_weak_data_pic.step);
    run_step.dependOn(&run_weak_function_pic.step);
    run_step.dependOn(&run_weak_call_pic.step);
    run_step.dependOn(&run_weak_first.step);
    run_step.dependOn(&run_strong_override.step);
    run_step.dependOn(&run_zig_weak_export.step);
    run_step.dependOn(&run_zig_weak_export_incremental.step);
    run_step.dependOn(&run_weak_call_ctors.step);
    run_step.dependOn(&run_zig_data_export.step);
    run_step.dependOn(&run_zig_data_export_pic.step);
    run_step.dependOn(&run_export_name_direct.step);
    run_step.dependOn(&run_export_name_relocatable.step);
    run_step.dependOn(&run_export_name_relocatable_lld.step);
    run_step.dependOn(&run_static_export.step);
    run_step.dependOn(&run_component_p2.step);
    run_step.dependOn(&run_component_p3.step);
    run_step.dependOn(&run_rdynamic_direct.step);
    run_step.dependOn(&run_rdynamic_object.step);
    run_step.dependOn(&run_rdynamic_library.step);

    // Only link by default, because running needs Wasmtime.
    const link_step = b.step("link", "Link the programs without running them");
    for (run_step.dependencies.items) |run_program| {
        for (run_program.dependencies.items) |link_program| link_step.dependOn(link_program);
    }
    link_step.dependOn(&weak_then_strong_error.step);
    link_step.dependOn(&strong_then_weak_error.step);
    link_step.dependOn(&check_import.step);
    link_step.dependOn(&check_explicit_import.step);
    link_step.dependOn(&zig_strong_missing.step);
    link_step.dependOn(&check_zig_strong_import.step);
    link_step.dependOn(&check_zig_strong_function.step);
    link_step.dependOn(&check_export_name_direct.step);
    link_step.dependOn(&check_export_name_relocatable.step);
    link_step.dependOn(&check_export_name_relocatable_lld.step);
    link_step.dependOn(&duplicate_export_error.step);
    link_step.dependOn(&check_stat_export.step);
    link_step.dependOn(&component_p2.step.step);
    link_step.dependOn(&component_p3.step.step);
    link_step.dependOn(&check_rdynamic_direct.step);
    link_step.dependOn(&check_rdynamic_object.step);
    link_step.dependOn(&check_rdynamic_library.step);
    link_step.dependOn(&check_rdynamic_unneeded.step);
    link_step.dependOn(&check_self_hosted_import.step);
    link_step.dependOn(&check_self_hosted_import_relocatable.step);
    link_step.dependOn(&check_self_hosted_import_lld.step);
    link_step.dependOn(&check_self_hosted_import_archive.step);
    link_step.dependOn(&check_weak_zig_data.step);
    for ([_][]const u8{ "archive_export_library.c", "archive_rdynamic_library.c" }) |library| {
        const run_archive_export = invokeI32(b, linkArchiveExport(b, optimize, library), "run", &.{}, "1\n");
        run_step.dependOn(&run_archive_export.step);
    }
    inline for (.{ .wasip2, .wasip3 }) |os| {
        const custom_realloc = linkCustomCabiRealloc(b, optimize, os);
        link_step.dependOn(&custom_realloc.step.step);
        const run_custom_realloc = b.addSystemCommand(&.{ "wasmtime", "run" });
        if (os == .wasip3) run_custom_realloc.addArgs(&.{
            "-W", "component-model-async=y,component-model-more-async-builtins=y",
            "-S", "p3=y",
        });
        run_custom_realloc.addFileArg(custom_realloc.output);
        run_custom_realloc.expectStdOutEqual("custom cabi_realloc\n");
        run_step.dependOn(&run_custom_realloc.step);
    }
    // Nothing but the WIT world refers to the function in the library.
    for ([_]ComponentLinker{ .own_library, .lld_library }) |linker| {
        const component = linkExportNameComponent(b, optimize, .wasip2, linker);
        const run_component = invokeComponent(b, component, .wasip2);
        run_component.expectStdOutEqual("7\n");
        run_step.dependOn(&run_component.step);
    }
    object_exports.add(b, optimize, run_step, link_step);
    run_step.dependOn(link_step);
    data_symbols.add(b, optimize, run_step);
    b.default_step = link_step;
}

const ComponentLink = struct {
    step: *std.Build.Step.Run,
    output: std.Build.LazyPath,
};

const ComponentLinker = enum { own, own_library, lld_library };

fn linkExportNameComponent(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    os_tag: std.Target.Os.Tag,
    linker: ComponentLinker,
) ComponentLink {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        if (os_tag == .wasip2) "wasm32-wasip2" else "wasm32-wasip3",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        if (linker == .lld_library) "-flld" else "-fno-lld",
        "-lc",
        "-mexec-model=reactor",
    });
    command.addPrefixedFileArg("-fwit-path=", b.path("component_export.wit"));
    command.addArg("-fwit-world=api");
    command.addFileArg(b.path("component_export.zig"));
    if (linker == .own) {
        command.addFileArg(b.path("component_export.c"));
    } else {
        const archive = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
        const library = archive.addOutputFileArg("libexport.a");
        archive.addFileArg(compileObject(b, b.path("component_export_library.c"), "component-export-library.o"));
        command.addFileArg(library);
    }
    const output = command.addPrefixedOutputFileArg(
        "-femit-bin=",
        if (os_tag == .wasip2) "component-export-p2.wasm" else "component-export-p3.wasm",
    );
    return .{ .step = command, .output = output };
}

fn invokeComponent(
    b: *std.Build,
    link: ComponentLink,
    os_tag: std.Target.Os.Tag,
) *std.Build.Step.Run {
    const command = if (os_tag == .wasip3) b.addSystemCommand(&.{
        "wasmtime",
        "run",
        "-W",
        "component-model-async=y,component-model-async-stackful=y,component-model-more-async-builtins=y",
        "-S",
        "p3=y",
        "--invoke",
        "add(3, 4)",
    }) else b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", "add(3, 4)" });
    command.addFileArg(link.output);
    command.expectStdOutEqual("700\n");
    return command;
}

fn linkDynamicStatExport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-wasi",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-lld",
        "-fno-entry",
        "-dynamic",
        "-lc",
    });
    command.addFileArg(object);
    return command.addPrefixedOutputFileArg("-femit-bin=", "stat-export.wasm");
}

fn linkWeakZigDataExport(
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
        "--export=wv",
    });
    command.addFileArg(b.path("weak_zig_data.zig"));
    command.addFileArg(strong);
    return command.addPrefixedOutputFileArg("-femit-bin=", "weak-zig-data.wasm");
}

const SelfHostedImportInput = enum {
    object,
    library,
};

fn compileSelfHostedImport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    input_kind: SelfHostedImportInput,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        if (input_kind == .object) "build-obj" else "build-lib",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-llvm",
        "-fno-lld",
    });
    command.addFileArg(b.path("self_hosted_import.zig"));
    return command.addPrefixedOutputFileArg(
        "-femit-bin=",
        if (input_kind == .object) "self-hosted-import.o" else "self-hosted-import.a",
    );
}

fn linkSelfHostedImport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    input: std.Build.LazyPath,
    relocatable: bool,
    use_lld: bool,
) std.Build.LazyPath {
    const final_input = if (relocatable) final_input: {
        const command = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "build-obj",
            "-target",
            "wasm32-freestanding",
            b.fmt("-O{s}", .{@tagName(optimize)}),
            "-fno-lld",
        });
        command.addFileArg(input);
        break :final_input command.addPrefixedOutputFileArg("-femit-bin=", "self-hosted-import-relocatable.o");
    } else input;
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        if (use_lld) "-flld" else "-fno-lld",
        "-fno-entry",
        "--export=use_host",
    });
    command.addFileArg(final_input);
    return command.addPrefixedOutputFileArg(
        "-femit-bin=",
        if (use_lld)
            "self-hosted-import-lld.wasm"
        else if (relocatable)
            "self-hosted-import-relocatable.wasm"
        else
            "self-hosted-import.wasm",
    );
}

const RdynamicInput = enum {
    direct,
    object,
    library,
    unneeded_library,
};

fn linkRdynamicExport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    input_kind: RdynamicInput,
) std.Build.LazyPath {
    const source = b.path("rdynamic_export.zig");
    const input = switch (input_kind) {
        .direct => source,
        .object, .library, .unneeded_library => input: {
            const command = b.addSystemCommand(&.{
                b.graph.zig_exe,
                if (input_kind == .object) "build-obj" else "build-lib",
                "-target",
                "wasm32-freestanding",
                b.fmt("-O{s}", .{@tagName(optimize)}),
                "-fllvm",
                "-fno-lld",
            });
            command.addFileArg(source);
            break :input command.addPrefixedOutputFileArg(
                "-femit-bin=",
                if (input_kind == .object) "rdynamic-export.o" else "rdynamic-export.a",
            );
        },
    };
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-lld",
        "-fno-entry",
        "-rdynamic",
    });
    if (input_kind == .direct) command.addArg("-fllvm");
    if (input_kind == .library) command.addArg("--export=go");
    command.addFileArg(input);
    return command.addPrefixedOutputFileArg("-femit-bin=", b.fmt("rdynamic-{s}.wasm", .{@tagName(input_kind)}));
}

fn compileFreestandingObject(
    b: *std.Build,
    source: std.Build.LazyPath,
    name: []const u8,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-freestanding",
        "-O2",
        "-c",
    });
    command.addFileArg(source);
    command.addArgs(&.{"-o"});
    return command.addOutputFileArg(name);
}

fn linkExportName(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
    relocatable: bool,
) std.Build.LazyPath {
    const input = if (relocatable) input: {
        const command = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "build-obj",
            "-target",
            "wasm32-freestanding",
            b.fmt("-O{s}", .{@tagName(optimize)}),
            "-fno-lld",
        });
        command.addFileArg(object);
        break :input command.addPrefixedOutputFileArg("-femit-bin=", "export-name-relocatable.o");
    } else object;
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-lld",
        "-fno-entry",
    });
    command.addFileArg(input);
    return command.addPrefixedOutputFileArg(
        "-femit-bin=",
        if (relocatable) "export-name-relocatable.wasm" else "export-name-direct.wasm",
    );
}

fn linkExportNameRelocatableLld(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
) std.Build.LazyPath {
    const relocatable = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-obj",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-lld",
    });
    relocatable.addFileArg(object);
    const relocatable_object = relocatable.addPrefixedOutputFileArg("-femit-bin=", "export-name-for-lld.o");
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-flld",
        "-fno-entry",
    });
    command.addFileArg(relocatable_object);
    return command.addPrefixedOutputFileArg("-femit-bin=", "export-name-relocatable-lld.wasm");
}

fn linkDuplicateExport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    first: std.Build.LazyPath,
    second: std.Build.LazyPath,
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
    command.addFileArg(first);
    command.addFileArg(second);
    _ = command.addPrefixedOutputFileArg("-femit-bin=", "duplicate-export.wasm");
    command.expectExitCode(1);
    command.expectStdErrMatch("symbol collision: duplicate");
    return command;
}

/// The library member is not used, so its export gives way to the program's.
fn linkArchiveExport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    library_source: []const u8,
) std.Build.LazyPath {
    const library = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-lib",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
    });
    library.addFileArg(b.path(library_source));
    const archive = library.addPrefixedOutputFileArg("-femit-bin=", "libarchive-export.a");

    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-lld",
        "-fno-entry",
        "-rdynamic",
    });
    command.addFileArg(b.path("archive_export_program.c"));
    command.addFileArg(archive);
    return command.addPrefixedOutputFileArg("-femit-bin=", "archive-export.wasm");
}

fn linkCustomCabiRealloc(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    os: std.Target.Os.Tag,
) ComponentLink {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        b.fmt("wasm32-{t}", .{os}),
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-lld",
        "-lc",
    });
    command.addFileArg(b.path("custom_cabi_realloc.c"));
    return .{
        .step = command,
        .output = command.addPrefixedOutputFileArg("-femit-bin=", b.fmt("custom-cabi-realloc-{t}.wasm", .{os})),
    };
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

fn linkStrongZigFunction(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-llvm",
        "-fno-lld",
        "-fno-entry",
        "--export=use_missing",
    });
    command.addFileArg(b.path("zig_strong_function.zig"));
    command.addFileArg(object);
    return command.addPrefixedOutputFileArg("-femit-bin=", "zig-strong-function.wasm");
}

fn linkZigDataWinner(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    definer: std.Build.LazyPath,
    user: std.Build.LazyPath,
    name: []const u8,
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
    command.addFileArg(b.path("zig_data_winner.zig"));
    command.addFileArg(definer);
    command.addFileArg(user);
    command.addArg("-lc");
    return command.addPrefixedOutputFileArg("-femit-bin=", name);
}

fn linkWeakCallCtors(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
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
        "--export=check",
    });
    command.addFileArg(object);
    return command.addPrefixedOutputFileArg("-femit-bin=", "weak-call-ctors.wasm");
}

fn linkWeakZigExport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
    incremental: bool,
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
    if (incremental) {
        command.addArg("-fincremental");
        const work_dir = b.addWriteFiles();
        _ = work_dir.add("keep", "");
        command.setCwd(work_dir.getDirectory());
    }
    command.addFileArg(b.path("zig_weak_export.zig"));
    command.addFileArg(object);
    command.addArg("-lc");
    return command.addPrefixedOutputFileArg(
        "-femit-bin=",
        if (incremental) "zig-weak-export-incremental.wasm" else "zig-weak-export.wasm",
    );
}

fn linkStrongZigMissing(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
) *std.Build.Step.Run {
    const command = strongZigMissingCommand(b, optimize, object);
    _ = command.addPrefixedOutputFileArg("-femit-bin=", "zig-strong-missing.wasm");
    command.expectExitCode(1);
    command.expectStdErrMatch("undefined data: d_missing");
    return command;
}

fn linkStrongZigImport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
) std.Build.LazyPath {
    const command = strongZigMissingCommand(b, optimize, object);
    command.addArg("--import-symbols");
    return command.addPrefixedOutputFileArg("-femit-bin=", "zig-strong-import.wasm");
}

fn strongZigMissingCommand(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-llvm",
        "-fno-lld",
        "-fno-entry",
        "--export=use_missing",
        "--export=use_data_missing",
    });
    command.addFileArg(b.path("zig_strong_missing.zig"));
    command.addFileArg(object);
    return command;
}

fn linkMixedUndefined(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    first: std.Build.LazyPath,
    second: std.Build.LazyPath,
    name: []const u8,
) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        "-O",
        @tagName(optimize),
        "-fno-lld",
        "-fno-entry",
        "--export=weak_use",
        "--export=strong_use",
    });
    command.addFileArg(first);
    command.addFileArg(second);
    _ = command.addPrefixedOutputFileArg("-femit-bin=", name);
    command.expectExitCode(1);
    command.expectStdErrMatch("undefined function: g_missing");
    command.expectStdErrMatch("undefined data: d_missing");
    return command;
}

fn linkMixedUndefinedImport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    first: std.Build.LazyPath,
    second: std.Build.LazyPath,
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
        "--export=weak_use",
        "--export=strong_use",
    });
    command.addFileArg(first);
    command.addFileArg(second);
    return command.addPrefixedOutputFileArg("-femit-bin=", name);
}

fn linkExplicitImport(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-freestanding",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fno-lld",
        "-fno-entry",
        "--export=use_import",
    });
    command.addFileArg(object);
    return command.addPrefixedOutputFileArg("-femit-bin=", "explicit-import.wasm");
}

fn checkFunctionImport(b: *std.Build, output: std.Build.LazyPath) *std.Build.Step.Run {
    return checkFunctionImportNamed(b, output, "env", "g_missing");
}

fn checkFunctionImportNamed(
    b: *std.Build,
    output: std.Build.LazyPath,
    module: []const u8,
    name: []const u8,
) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
    command.addFileArg(b.path("check_function_import.zig"));
    command.addArg("--");
    command.addFileArg(output);
    command.addArgs(&.{ module, name });
    return command;
}

fn linkWeakUndefined(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    object: std.Build.LazyPath,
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
        "--export=data_address",
        "--export=function_address",
        "--export=call_weak",
    });
    command.addFileArg(object);
    return command.addPrefixedOutputFileArg("-femit-bin=", "weak-undefined.wasm");
}

fn invokeWeakUndefined(
    b: *std.Build,
    wasm: std.Build.LazyPath,
    function: []const u8,
    expect_trap: bool,
) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{ "wasmtime", "run", "--invoke", function });
    command.addFileArg(wasm);
    if (expect_trap) {
        command.expectExitCode(134);
        command.expectStdErrMatch("wasm `unreachable` instruction executed");
    } else {
        command.expectStdOutEqual("0\n");
        command.expectStdErrMatch("warning: using `--invoke`");
    }
    return command;
}

fn linkSelfHostedWeakData(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    root: std.Build.LazyPath,
    first: std.Build.LazyPath,
    second: std.Build.LazyPath,
    name: []const u8,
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
    command.addFileArg(root);
    command.addFileArg(first);
    command.addFileArg(second);
    command.addArg("-lc");
    return command.addPrefixedOutputFileArg("-femit-bin=", name);
}

fn compileTlsObject(b: *std.Build, source: std.Build.LazyPath, name: []const u8) std.Build.LazyPath {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-wasi",
        "-O2",
        "-Xclang",
        "-target-feature",
        "-Xclang",
        "+atomics",
        "-Xclang",
        "-target-feature",
        "-Xclang",
        "+bulk-memory",
        "-c",
    });
    command.addFileArg(source);
    command.addArg("-o");
    return command.addOutputFileArg(name);
}

/// Each thread has its own global for the address of a thread-local variable.
fn runTlsGot(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    got: std.Build.LazyPath,
    data: std.Build.LazyPath,
) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-exe",
        "-target",
        "wasm32-wasi",
        "-mcpu=bleeding_edge",
        "-O",
        @tagName(optimize),
        "-fno-single-threaded",
        "-fno-lld",
        "-fno-entry",
        "--shared-memory",
        "--max-memory=67108864",
    });
    command.addFileArg(got);
    command.addFileArg(data);
    command.addArg("-lc");
    const program = command.addPrefixedOutputFileArg("-femit-bin=", "tls-got.wasm");

    const run = b.addSystemCommand(&.{ "wasmtime", "run", "-Wthreads=y,shared-memory=y", "--invoke", "check" });
    run.addFileArg(program);
    run.expectStdErrMatch("warning: using `--invoke`");
    run.expectStdOutEqual("7\n");
    return run;
}

fn runWeakExports(b: *std.Build, optimize: std.builtin.OptimizeMode, use_llvm: bool) *std.Build.Step.Run {
    const exe = b.addExecutable(.{
        .name = "weak-exports",
        .root_module = b.createModule(.{
            .root_source_file = b.path("weak_exports.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
            .optimize = optimize,
        }),
        .use_llvm = use_llvm,
    });
    const run = b.addSystemCommand(&.{ "wasmtime", "run" });
    run.addArtifactArg(exe);
    run.expectStdErrEqual("2 2 2\n");
    return run;
}

/// The threads of WASI 0.3 share the globals, so the linker replaces those with thread-local addresses.
fn runTlsThreads(b: *std.Build, optimize: std.builtin.OptimizeMode, got: std.Build.LazyPath) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{
        b.graph.zig_exe,        "build-exe",
        "-target",              "wasm32-wasip3",
        "-O",                   @tagName(optimize),
        "-fno-single-threaded", "-lc",
    });
    command.addFileArg(b.path("tls_threads.c"));
    command.addFileArg(got);
    const program = command.addPrefixedOutputFileArg("-femit-bin=", "tls-threads.wasm");

    const run = b.addSystemCommand(&.{
        "wasmtime",                                                                                    "run",
        "-Wcomponent-model-async=y,component-model-more-async-builtins=y,component-model-threading=y", "-Sp3=y",
    });
    run.addFileArg(program);
    run.expectStdOutEqual("0 wrong\n");
    return run;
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
