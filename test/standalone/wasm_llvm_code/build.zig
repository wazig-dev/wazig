//! Tests that the linker does not undo what LLVM did, and that release builds are small.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const check = b.addExecutable(.{
        .name = "check",
        .root_module = b.createModule(.{ .root_source_file = b.path("check.zig"), .target = b.graph.host }),
    });
    const run_step = b.step("run", "Check and run the programs");
    const link_step = b.step("link", "Check the programs without running them");
    run_step.dependOn(link_step);
    b.default_step = link_step; // Running needs Wasmtime.

    // Only our own linker has an optimizer. It works on Zig code that was compiled without LLVM.
    // `volatile` loads and stores of shared memory must stay as they are.
    for ([_]bool{ false, true }) |with_zig| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe,             "build-exe",
            "-fno-lld",                  "-target",
            "wasm32-freestanding",       "-mcpu=generic+atomics+bulk_memory",
            "--import-memory",           "--shared-memory",
            "--max-memory=16777216",     "-fno-entry",
            b.fmt("-O{t}", .{optimize}),
        });
        if (with_zig) {
            link.addArg("-fno-llvm");
            link.addFileArg(b.path("mixed.zig"));
        }
        link.addArgs(&.{ "-cflags", "-O2", "-fno-sanitize=undefined", "--" });
        link.addFileArg(b.path("volatile.c"));
        const wasm = link.addPrefixedOutputFileArg("-femit-bin=", "volatile.wasm");
        const checks = [_][]const []const u8{
            &.{ "wait_for_flag", "0340", "280200" }, // The load is in the loop.
            &.{ "load_twice", "280200", "280200" },
            &.{ "store_three", "360200", "360200", "360204" },
            &.{ "copy_once", "fc0a0000" }, // memory.copy
        };
        for (checks[0..if (with_zig) 4 else 3]) |args| {
            const run = b.addRunArtifact(check);
            run.addArg("code");
            run.addFileArg(wasm);
            run.addArgs(args);
            run.expectExitCode(0);
            link_step.dependOn(&run.step);
        }
    }

    // An object says that it was compiled without LLVM, also if it is stripped. In the program, only its
    // code is optimized: a call is replaced by the function in Zig, and stays in C. The debug
    // information of the C code would prevent that.
    {
        const compile = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-obj",           "-fno-llvm",                 "-fstrip",
            "-target",       "wasm32-freestanding", b.fmt("-O{t}", .{optimize}),
        });
        compile.addFileArg(b.path("multiply.zig"));
        const object = compile.addPrefixedOutputFileArg("-femit-bin=", "multiply.o");

        const link = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe", "-fno-lld",          "-target",                   "wasm32-freestanding",
            "-fno-entry",    "-fstrip",   "--export=from_zig", b.fmt("-O{t}", .{optimize}),
        });
        link.addFileArg(object);
        link.addArgs(&.{ "-cflags", "-O2", "-fno-sanitize=undefined", "--" });
        link.addFileArg(b.path("noinline.c"));
        const wasm = link.addPrefixedOutputFileArg("-femit-bin=", "multiply.wasm");
        for ([_][2][]const u8{
            .{ "from_zig", "410b6c" }, // i32.const 11; i32.mul
            .{ "first", "41026a" }, // i32.const 2; i32.add
        }) |args| {
            const run = b.addRunArtifact(check);
            run.addArg("code");
            run.addFileArg(wasm);
            run.addArgs(&args);
            run.expectExitCode(0);
            link_step.dependOn(&run.step);
        }
    }

    for ([_][]const u8{ "-flld", "-fno-lld" }) |linker| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe,             "build-exe",
            linker,                      "-target",
            "wasm32-freestanding",       "-fno-entry",
            b.fmt("-O{t}", .{optimize}), "-fno-strip",
        });
        link.addFileArg(b.path("noinline.c"));
        const run = b.addRunArtifact(check);
        run.addArg("names");
        run.addFileArg(link.addPrefixedOutputFileArg("-femit-bin=", "noinline.wasm"));
        run.addArgs(&.{ "first", "second", "third" });
        run.expectExitCode(0);
        link_step.dependOn(&run.step);
    }

    // The compiler replaces some operations with vectors, because LLVM has bugs with them. The code must
    // still use the instructions for vectors.
    for ([_][]const []const u8{ &.{}, &.{ "-flto", "-fno-lld" }, &.{ "-flto", "-flld" } }) |lto| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe,       "build-exe",             "-fllvm",     "-target",
            "wasm32-freestanding", "-mcpu=generic+simd128", "-fno-entry", "--export=shift_all",
            "--export=mask",       "--export=less",         "-fstrip",    b.fmt("-O{t}", .{optimize}),
        });
        link.addArgs(lto);
        link.addFileArg(b.path("simd.zig"));
        const wasm = link.addPrefixedOutputFileArg("-femit-bin=", "simd.wasm");
        for ([_][]const []const u8{
            &.{ "shift_all", "fd6d" }, // i8x16.shr_u
            &.{ "mask", "fd64", "fd64" }, // i8x16.bitmask
            &.{ "less", "fd43", "fd43" }, // f32x4.lt
        }) |args| {
            const run = b.addRunArtifact(check);
            run.addArg("code");
            run.addFileArg(wasm);
            run.addArgs(args);
            run.expectExitCode(0);
            link_step.dependOn(&run.step);
        }
    }

    // LLVM and our own backend compile the functions of all modules for the CPU features of all modules.
    for ([_]bool{ true, false }) |use_llvm| {
        for ([_][2][]const u8{
            .{ "generic+simd128", "generic" },
            .{ "generic", "generic+simd128" },
            .{ "mvp", "generic" },
            .{ "generic", "mvp" },
        }) |cpus| {
            var modules: [2]*std.Build.Module = undefined;
            for (&modules, cpus, [_][]const u8{ "features.zig", "features_other.zig" }) |*module, cpu, source| {
                module.* = b.createModule(.{
                    .root_source_file = b.path(source),
                    .target = b.resolveTargetQuery(std.Target.Query.parse(.{
                        .arch_os_abi = "wasm32-wasi",
                        .cpu_features = cpu,
                    }) catch unreachable),
                    .optimize = optimize,
                });
            }
            modules[0].addImport("other", modules[1]);
            const exe = b.addExecutable(.{ .name = "features", .root_module = modules[0], .use_llvm = use_llvm });
            link_step.dependOn(&exe.step);
            const run = b.addSystemCommand(&.{ "wasmtime", "run" });
            run.addArtifactArg(exe);
            run.expectStdErrEqual("{ 6, 8, 10, 12 } { 11, 22, 33, 44 } { true, false, true, false } 5 bc\n");
            run_step.dependOn(&run.step);
        }
    }

    // C code, and code that LLVM generates for LTO, in our own linker and in LLD.
    for ([_][]const u8{ "-mcpu=generic", "-mcpu=generic+simd128" }) |cpu| {
        for ([_][]const []const u8{ &.{}, &.{ "-flto", "-fuse-ld=wazig" }, &.{ "-flto", "-fuse-ld=lld" } }) |lto| {
            const compile = b.addSystemCommand(&.{
                b.graph.zig_exe, "cc", "-target", "wasm32-wasi", cpu, if (optimize == .debug) "-O0" else "-O2",
            });
            compile.addArgs(lto);
            compile.addFileArg(b.path("vectors.c"));
            compile.addArg("-o");
            const wasm = compile.addOutputFileArg("vectors.wasm");
            link_step.dependOn(&compile.step);
            const run = b.addSystemCommand(&.{ "wasmtime", "run" });
            run.addFileArg(wasm);
            run.expectStdOutEqual("ok\n");
            run_step.dependOn(&run.step);
        }
    }

    // .NET runs Binaryen on programs with debug information. The code of libc comes from LLVM too.
    for ([_][]const []const u8{ &.{}, &.{"-flto"} }) |lto| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe",  "-fllvm", "-target",                   "wasm32-wasi",
            "-fno-entry",    "-fno-strip", "-lc",    b.fmt("-O{t}", .{optimize}), "--export=mask",
        });
        link.addArgs(lto);
        link.addFileArg(b.path("simd.zig"));
        link.addFileArg(b.path("hello.c"));
        const run = b.addRunArtifact(check);
        run.addArg("lines");
        run.addFileArg(link.addPrefixedOutputFileArg("-femit-bin=", "lines.wasm"));
        run.expectExitCode(0);
        link_step.dependOn(&run.step);
    }

    // Both linkers leave out the padding of numbers in stripped programs.
    const size = b.addRunArtifact(check);
    size.addArg("size");
    for ([_][]const u8{ "-fno-lld", "-flld" }) |linker| {
        const link = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe",                 linker,    "-target",
            "wasm32-wasi",   b.fmt("-O{t}", .{optimize}), "-fstrip", "-lc",
        });
        link.addFileArg(b.path("hello.c"));
        const wasm = link.addPrefixedOutputFileArg("-femit-bin=", "hello.wasm");
        size.addFileArg(wasm);

        const run = b.addSystemCommand(&.{ "wasmtime", "run" });
        run.addFileArg(wasm);
        run.expectStdOutEqual("42 0.500000 text\n");
        run_step.dependOn(&run.step);
    }
    size.expectExitCode(0);
    link_step.dependOn(&size.step);
}
