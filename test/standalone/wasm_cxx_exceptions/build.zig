const std = @import("std");

const main_output = "caught: boom\nrethrown: 42\nvariant: std::get: wrong alternative for variant\n";

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    const link_step = b.step("link", "Link C++ code that throws and catches exceptions");
    const run_step = b.step("run", "Run the executables");
    b.default_step = link_step;

    const target_with_exceptions = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasip2,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
    });
    const target_without_exceptions = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasip2,
    });
    const feature_only = b.addObject(.{
        .name = "feature-only",
        .root_module = b.createModule(.{
            .target = target_with_exceptions,
            .optimize = optimize,
        }),
    });
    feature_only.root_module.addCSourceFile(.{ .file = b.path("feature_only.c") });
    link_step.dependOn(&feature_only.step);
    run_step.dependOn(&feature_only.step);

    const c_without_exceptions = b.createModule(.{
        .root_source_file = b.path("c_module.zig"),
        .target = target_without_exceptions,
        .optimize = optimize,
    });
    c_without_exceptions.addCSourceFile(.{
        .file = b.path("exceptions.cpp"),
        .flags = &.{"-fwasm-exceptions"},
    });
    const root_with_exceptions = b.createModule(.{
        .root_source_file = b.path("root.zig"),
        .target = target_with_exceptions,
        .optimize = optimize,
    });
    root_with_exceptions.addImport("c", c_without_exceptions);
    const root_feature = b.addObject(.{
        .name = "root-feature-c-no-feature",
        .root_module = root_with_exceptions,
    });
    run_step.dependOn(&root_feature.step);

    for ([_][]const u8{ "-fwasm-exceptions", "-fexceptions" }) |flag| {
        const c_with_exceptions = b.createModule(.{
            .root_source_file = b.path("c_module.zig"),
            .target = target_with_exceptions,
            .optimize = optimize,
        });
        c_with_exceptions.addCSourceFile(.{
            .file = b.path("exceptions.cpp"),
            .flags = &.{flag},
        });
        const root_without_exceptions = b.createModule(.{
            .root_source_file = b.path("root.zig"),
            .target = target_without_exceptions,
            .optimize = optimize,
        });
        root_without_exceptions.addImport("c", c_with_exceptions);
        const c_feature = b.addObject(.{
            .name = "root-no-feature-c-feature",
            .root_module = root_without_exceptions,
        });
        run_step.dependOn(&c_feature.step);
    }

    for ([_]std.Target.Os.Tag{ .wasip2, .wasip3 }) |os_tag| {
        const target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = os_tag,
            .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
        });
        for ([_]std.zig.LtoMode{ .none, .full, .thin }) |lto| for ([_]bool{ true, false }) |use_lld| {
            const exe = addExecutable(b, target, optimize, b.fmt("eh-{t}-{t}-{s}", .{
                os_tag, lto, if (use_lld) "lld" else "no-lld",
            }));
            exe.lto = lto;
            exe.use_lld = use_lld;
            link_step.dependOn(&exe.step);
            addRun(b, run_step, exe, os_tag, main_output);
        };

        // The CPU feature is enough for C++.
        const feature_only_cxx = b.addExecutable(.{
            .name = b.fmt("eh-{t}-feature-only", .{os_tag}),
            .root_module = createModule(b, target, optimize),
        });
        feature_only_cxx.root_module.addCSourceFiles(.{ .files = &.{ "main.cpp", "archive_exceptions.cpp" } });
        link_step.dependOn(&feature_only_cxx.step);
        addRun(b, run_step, feature_only_cxx, os_tag, main_output);

        const archive = b.addLibrary(.{
            .linkage = .static,
            .name = b.fmt("eh-archive-{t}", .{os_tag}),
            .root_module = createModule(b, target, optimize),
            .use_lld = false,
        });
        archive.root_module.addCSourceFile(.{ .file = b.path("archive_exceptions.cpp"), .flags = &.{"-fwasm-exceptions"} });

        const archive_exe = b.addExecutable(.{
            .name = b.fmt("eh-{t}-archive-no-lld", .{os_tag}),
            .root_module = createModule(b, target, optimize),
            .use_lld = false,
        });
        archive_exe.root_module.addCSourceFile(.{ .file = b.path("main.cpp"), .flags = &.{"-fwasm-exceptions"} });
        archive_exe.root_module.export_symbol_names = &.{"__cpp_exception"};
        archive_exe.root_module.linkLibrary(archive);
        link_step.dependOn(&archive_exe.step);
        addRun(b, run_step, archive_exe, os_tag, main_output);

        // The block that catches refers to its type by number. That number is signed, so in a
        // stripped program, which has numbers without padding, 64 still needs two bytes.
        for ([_]bool{ false, true }) |use_lld| {
            const many_types = b.addExecutable(.{
                .name = b.fmt("eh-{t}-many-types-{s}", .{ os_tag, if (use_lld) "lld" else "no-lld" }),
                .root_module = createModule(b, target, optimize),
                .use_lld = use_lld,
            });
            many_types.root_module.strip = true;
            many_types.root_module.addCSourceFiles(.{
                .files = &.{ "many_types.cpp", "many_types_main.cpp" },
                .flags = &.{"-fwasm-exceptions"},
            });
            link_step.dependOn(&many_types.step);
            addRun(b, run_step, many_types, os_tag, "caught 5\n");
        }

        const bitcode = b.addObject(.{
            .name = b.fmt("eh-bitcode-{t}", .{os_tag}),
            .root_module = createModule(b, target, optimize),
        });
        bitcode.lto = .full;
        bitcode.root_module.addCSourceFile(.{
            .file = b.path("bitcode_throw.cpp"),
            .flags = &.{"-fwasm-exceptions"},
        });

        const bitcode_exe = b.addExecutable(.{
            .name = b.fmt("eh-bitcode-link-{t}", .{os_tag}),
            .root_module = createModule(b, target, optimize),
        });
        bitcode_exe.root_module.addCSourceFile(.{
            .file = b.path("bitcode_main.cpp"),
            .flags = &.{"-fwasm-exceptions"},
        });
        bitcode_exe.root_module.addObject(bitcode);
        link_step.dependOn(&bitcode_exe.step);
        addRun(
            b,
            run_step,
            bitcode_exe,
            os_tag,
            "destroyed bitcode guard\ncaught bitcode: 42\n",
        );
    }

    for ([_]std.Target.Cpu.Arch{ .wasm32, .wasm64 }) |cpu_arch| {
        const target = b.resolveTargetQuery(.{
            .cpu_arch = cpu_arch,
            .os_tag = .wasip3,
            .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
        });

        for ([_]std.zig.LtoMode{ .none, .full, .thin }) |lto| {
            const name = b.fmt("eh-threads-{t}-{t}", .{ cpu_arch, lto });
            const threads = addThreadedExecutable(b, target, optimize, name, "threads.cpp");
            threads.lto = lto;
            link_step.dependOn(&threads.step);
            addThreadedRun(b, run_step, threads, cpu_arch, null);
        }

        const terminate = addThreadedExecutable(b, target, optimize, b.fmt("eh-thread-terminate-{t}", .{cpu_arch}), "thread_terminate.cpp");
        link_step.dependOn(&terminate.step);
        addThreadedRun(b, run_step, terminate, cpu_arch, "terminated: boom\n");

        const setjmp_threads = b.addExecutable(.{
            .name = b.fmt("setjmp-threads-{t}", .{cpu_arch}),
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .single_threaded = false,
            }),
            .use_llvm = true,
            .use_lld = false,
        });
        setjmp_threads.root_module.addCSourceFile(.{
            .file = b.path("thread_setjmp.c"),
            .flags = &.{ "-mllvm", "-wasm-enable-sjlj" },
        });
        setjmp_threads.root_module.linkSystemLibrary("setjmp", .{});
        setjmp_threads.rdynamic = true;
        link_step.dependOn(&setjmp_threads.step);
        addThreadedRun(b, run_step, setjmp_threads, cpu_arch, null);
    }

    const auto_feature = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasip2",
        "-fwasm-exceptions",
        switch (optimize) {
            .debug => "-O0",
            .safe, .fast => "-O2",
            .small => "-Os",
        },
    });
    auto_feature.addFileArg(b.path("main.cpp"));
    auto_feature.addFileArg(b.path("archive_exceptions.cpp"));
    auto_feature.addArg("-o");
    const auto_feature_wasm = auto_feature.addOutputFileArg("auto-feature.wasm");
    const run_auto_feature = b.addSystemCommand(&.{ "wasmtime", "run" });
    run_auto_feature.addFileArg(auto_feature_wasm);
    run_auto_feature.expectStdOutEqual(main_output);
    run_step.dependOn(&run_auto_feature.step);

    const explicitly_disabled = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic-exception_handling",
        "-fwasm-exceptions",
        "-c",
    });
    explicitly_disabled.addFileArg(b.path("main.cpp"));
    explicitly_disabled.addArgs(&.{ "-o", "/dev/null" });
    explicitly_disabled.expectExitCode(1);
    explicitly_disabled.expectStdErrMatch("exception handling flags require the exception_handling CPU feature");
    run_step.dependOn(&explicitly_disabled.step);

    const disabled_last = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic-exception_handling",
        "-Xclang",
        "-mllvm",
        "-Xclang",
        "-wasm-enable-sjlj=false",
        "-c",
    });
    disabled_last.addFileArg(b.path("feature_only.c"));
    disabled_last.addArgs(&.{ "-o", "/dev/null" });
    run_step.dependOn(&disabled_last.step);

    const enabled_last = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "cc",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic-exception_handling",
        "-Xclang",
        "-mllvm",
        "-Xclang",
        "-wasm-enable-sjlj=false",
        "-Xclang",
        "-mllvm",
        "-Xclang",
        "-wasm-enable-sjlj=TRUE",
        "-c",
    });
    enabled_last.addFileArg(b.path("feature_only.c"));
    enabled_last.addArgs(&.{ "-o", "/dev/null" });
    enabled_last.expectExitCode(1);
    enabled_last.expectStdErrMatch("exception handling flags require the exception_handling CPU feature");
    run_step.dependOn(&enabled_last.step);

    const exceptions_asm = compileToAssembly(b, "c++", &.{
        "-target",
        "wasm32-wasip2",
        "-fwasm-exceptions",
    }, "exceptions.cpp", "exceptions.s");
    expectAssemblyMatch(b, run_step, exceptions_asm, "try_table", true);

    const eh_asm = compileToAssembly(b, "c++", &.{
        "-target",
        "wasm32-wasip2",
        "-mllvm",
        "-wasm-enable-eh",
    }, "exceptions.cpp", "eh.s");
    expectAssemblyMatch(b, run_step, eh_asm, "try_table", true);

    // `-fexceptions`, which the launchers of `wazig wasi-sdk` pass, turns exceptions on, but does not
    // say how they work.
    const feature_asm = compileToAssembly(b, "c++", &.{
        "-target",
        "wasm32-wasip1",
        "-mcpu=generic+exception_handling",
        "-fexceptions",
        "-O2",
    }, "exceptions.cpp", "feature.s");
    expectAssemblyMatch(b, run_step, feature_asm, "try_table", true);

    const no_exceptions = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic+exception_handling",
        "-fexceptions",
        "-fno-exceptions",
        "-c",
    });
    no_exceptions.addFileArg(b.path("no_exceptions.cpp"));
    no_exceptions.addArgs(&.{ "-o", "/dev/null" });
    run_step.dependOn(&no_exceptions.step);

    // Only LLVM sees this option, but Clang has to use the same model.
    const llvm_option_asm = compileToAssembly(b, "c++", &.{
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic+exception_handling",
        "-Xclang",
        "-mllvm",
        "-Xclang",
        "--wasm-enable-eh",
        "-O2",
    }, "exceptions.cpp", "llvm-option.s");
    expectAssemblyMatch(b, run_step, llvm_option_asm, "try_table", true);

    // These options do not work together with `-fwasm-exceptions`, and must not crash LLVM.
    for ([_][]const u8{ "--wasm-enable-eh=false", "-enable-emscripten-sjlj" }) |option| {
        const other_model = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "c++",
            "-target",
            "wasm32-wasip2",
            "-mcpu=generic+exception_handling",
            "-mllvm",
            option,
            "-O2",
            "-c",
        });
        other_model.addFileArg(b.path("ordinary_exceptions.cpp"));
        other_model.addArgs(&.{ "-o", "/dev/null" });
        run_step.dependOn(&other_model.step);
    }

    // There is no library that catches exceptions here, so the program must not need one.
    const freestanding_asm = compileToAssembly(b, "c++", &.{
        "-target",
        "wasm32-freestanding",
        "-mcpu=generic+exception_handling",
        "-O2",
    }, "exceptions.cpp", "freestanding.s");
    expectAssemblyMatch(b, run_step, freestanding_asm, "might_throw", true);
    expectAssemblyMatch(b, run_step, freestanding_asm, "try_table|__cxa_begin_catch", false);

    const sjlj_asm = compileToAssembly(b, "cc", &.{
        "-target",
        "wasm32-wasip2",
        "-mllvm",
        "-wasm-enable-sjlj",
    }, "sjlj.c", "sjlj.s");
    expectAssemblyMatch(b, run_step, sjlj_asm, "try_table", true);

    const legacy_asm = compileToAssembly(b, "c++", &.{
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic+exception_handling",
        "-fwasm-exceptions",
        "-mllvm",
        "-wasm-use-legacy-eh=true",
    }, "exceptions.cpp", "legacy.s");
    expectAssemblyMatch(b, run_step, legacy_asm, "try_table", false);
    expectAssemblyMatch(b, run_step, legacy_asm, "^[[:space:]]+try([[:space:]]|$)", true);

    const legacy_link = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic+exception_handling",
        "-fwasm-exceptions",
        "-flto",
        "-mllvm",
        "-wasm-use-legacy-eh=TRUE",
    });
    legacy_link.addFileArg(b.path("main.cpp"));
    legacy_link.addFileArg(b.path("archive_exceptions.cpp"));
    legacy_link.addArg("-o");
    const legacy_wasm = legacy_link.addOutputFileArg("legacy.wasm");
    const legacy_encoding = b.addSystemCommand(&.{ "wasmtime", "compile", "-o" });
    _ = legacy_encoding.addOutputFileArg("legacy.cwasm");
    legacy_encoding.addFileArg(legacy_wasm);
    legacy_encoding.expectExitCode(1);
    legacy_encoding.expectStdErrMatch("legacy_exceptions feature required for try instruction");
    run_step.dependOn(&legacy_encoding.step);

    const response_file = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-obj",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic+exception_handling",
        "-lc",
        "-cflags",
        "@sjlj.rsp",
        "--",
    });
    response_file.addFileArg(b.path("sjlj.c"));
    _ = response_file.addPrefixedOutputFileArg("-femit-bin=", "response-file.o");
    run_step.dependOn(&response_file.step);

    const ordinary_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasip2,
    });
    const ordinary_bitcode = b.addObject(.{
        .name = "ordinary-exceptions",
        .root_module = b.createModule(.{
            .target = ordinary_target,
            .optimize = optimize,
        }),
    });
    ordinary_bitcode.lto = .full;
    ordinary_bitcode.root_module.addCSourceFile(.{
        .file = b.path("ordinary_exceptions.cpp"),
        .flags = &.{"-fexceptions"},
    });

    const ordinary_object = b.addObject(.{
        .name = "ordinary-exceptions-object",
        .root_module = b.createModule(.{
            .target = ordinary_target,
            .optimize = optimize,
        }),
    });
    ordinary_object.root_module.addCSourceFile(.{
        .file = b.path("ordinary_exceptions.cpp"),
        .flags = &.{"-fexceptions"},
    });
    const compatible = b.addExecutable(.{
        .name = "ordinary-exceptions-with-wasm-eh-object",
        .root_module = b.createModule(.{
            .target = target_with_exceptions,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
        }),
    });
    compatible.root_module.addObject(ordinary_object);
    // Without a user of the binary, `build` does not link it.
    compatible.getEmittedBin().addStepDependencies(link_step);
    compatible.getEmittedBin().addStepDependencies(run_step);

    for ([_]bool{ true, false }) |use_lld| {
        const incompatible = b.addExecutable(.{
            .name = b.fmt("ordinary-exceptions-with-wasm-eh{s}", .{if (use_lld) "" else "-no-lld"}),
            .root_module = b.createModule(.{
                .target = target_with_exceptions,
                .optimize = optimize,
                .link_libc = true,
                .link_libcpp = true,
            }),
        });
        incompatible.use_lld = use_lld;
        incompatible.root_module.addObject(ordinary_bitcode);
        incompatible.expect_errors = .{
            .contains = "uses ordinary C++ exceptions; compile it with -fwasm-exceptions or -fno-exceptions when targeting WebAssembly exception handling",
        };
        incompatible.getEmittedBin().addStepDependencies(link_step);
        incompatible.getEmittedBin().addStepDependencies(run_step);
    }

    const incompatible_cxx = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "c++",
        "-target",
        "wasm32-wasip2",
        "-mcpu=generic+exception_handling",
        "-flto",
    });
    incompatible_cxx.addFileArg(ordinary_bitcode.getEmittedBin());
    incompatible_cxx.addArg("-o");
    _ = incompatible_cxx.addOutputFileArg("ordinary-exceptions.wasm");
    incompatible_cxx.expectExitCode(1);
    incompatible_cxx.expectStdErrMatch("uses ordinary C++ exceptions");
    run_step.dependOn(&incompatible_cxx.step);

    const ordinary_archive = b.addLibrary(.{
        .name = "ordinary-exceptions-archive",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = ordinary_target,
            .optimize = optimize,
        }),
    });
    ordinary_archive.lto = .full;
    ordinary_archive.root_module.addCSourceFile(.{
        .file = b.path("ordinary_archive.cpp"),
        .flags = &.{"-fexceptions"},
    });

    const unused_archive = addExecutable(b, target_with_exceptions, optimize, "unused-ordinary-exceptions-archive");
    unused_archive.root_module.linkLibrary(ordinary_archive);
    link_step.dependOn(&unused_archive.step);
    addRun(b, run_step, unused_archive, .wasip2, main_output);

    const incompatible_archive = b.addExecutable(.{
        .name = "ordinary-exceptions-archive-with-wasm-eh",
        .root_module = b.createModule(.{
            .target = target_with_exceptions,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
        }),
    });
    incompatible_archive.root_module.addCSourceFile(.{ .file = b.path("ordinary_archive_main.cpp") });
    incompatible_archive.root_module.linkLibrary(ordinary_archive);
    incompatible_archive.expect_errors = .{
        .contains = "uses ordinary C++ exceptions; compile it with -fwasm-exceptions or -fno-exceptions when targeting WebAssembly exception handling",
    };
    incompatible_archive.getEmittedBin().addStepDependencies(link_step);
    incompatible_archive.getEmittedBin().addStepDependencies(run_step);
}

fn compileToAssembly(
    b: *std.Build,
    compiler: []const u8,
    args: []const []const u8,
    source: []const u8,
    output: []const u8,
) std.Build.LazyPath {
    const compile = b.addSystemCommand(&.{ b.graph.zig_exe, compiler });
    compile.addArgs(args);
    compile.addArg("-Wno-unused-command-line-argument");
    compile.addArg("-S");
    compile.addFileArg(b.path(source));
    compile.addArg("-o");
    return compile.addOutputFileArg(output);
}

fn expectAssemblyMatch(
    b: *std.Build,
    run_step: *std.Build.Step,
    assembly: std.Build.LazyPath,
    pattern: []const u8,
    should_match: bool,
) void {
    const grep = b.addSystemCommand(&.{ "grep", "-Eq", pattern });
    grep.addFileArg(assembly);
    if (!should_match) grep.expectExitCode(1);
    run_step.dependOn(&grep.step);
}

fn addExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = createModule(b, target, optimize),
    });
    exe.root_module.addCSourceFile(.{ .file = b.path("main.cpp"), .flags = &.{"-fwasm-exceptions"} });
    exe.root_module.addCSourceFile(.{ .file = b.path("archive_exceptions.cpp"), .flags = &.{"-fwasm-exceptions"} });
    return exe;
}

fn createModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
}

fn addThreadedExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    source: []const u8,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
            .single_threaded = false,
        }),
        .use_llvm = true,
        .use_lld = false,
    });
    exe.root_module.addCSourceFile(.{ .file = b.path(source), .flags = &.{"-fwasm-exceptions"} });
    return exe;
}

fn addThreadedRun(
    b: *std.Build,
    run_step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    cpu_arch: std.Target.Cpu.Arch,
    expected_stdout: ?[]const u8,
) void {
    const features = if (cpu_arch == .wasm64)
        "component-model-memory64=y,component-model-async=y,component-model-more-async-builtins=y,component-model-threading=y"
    else
        "component-model-async=y,component-model-more-async-builtins=y,component-model-threading=y";
    const run = b.addSystemCommand(&.{ "wasmtime", "run", "-W", features, "-S", "p3=y" });
    run.addArtifactArg(exe);
    if (expected_stdout) |stdout| run.expectStdOutEqual(stdout);
    run_step.dependOn(&run.step);
}

fn addRun(
    b: *std.Build,
    run_step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    os_tag: std.Target.Os.Tag,
    expected_stdout: []const u8,
) void {
    const run = if (os_tag == .wasip3) b.addSystemCommand(&.{
        "wasmtime",
        "run",
        "-W",
        "component-model-async=y,component-model-more-async-builtins=y",
        "-S",
        "p3=y,inherit-network=y,allow-ip-name-lookup=y",
    }) else b.addRunArtifact(exe);
    if (os_tag == .wasip3) run.addArtifactArg(exe);
    run.expectStdOutEqual(expected_stdout);
    run_step.dependOn(&run.step);
}
