//! Links Windows resources, a DLL without its import library, static libraries, and what Windows needs to unwind
//! the stack. Also the debug information of objects, and a program that is too large. `dump.zig` shows what is in
//! the programs and in the DLLs, and on Windows the programs also run.

const std = @import("std");

const Linker = enum { own, own_llvm, lld };

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    const dump = b.addExecutable(.{
        .name = "dump",
        .root_module = b.createModule(.{ .root_source_file = b.path("dump.zig"), .target = b.graph.host }),
    });

    const compile_third = b.addSystemCommand(&.{ b.graph.zig_exe, "rc", "/:auto-includes", "none", "--" });
    compile_third.addFileArg(b.path("third.rc"));
    const third = compile_third.addOutputFileArg("third.res");

    const debug_object = b.addObject(.{
        .name = "object",
        .root_module = debugModule(b, target, "object"),
        .use_llvm = false,
        .use_lld = false,
    });
    const debug_library = b.addLibrary(.{
        .name = "library",
        .linkage = .static,
        .root_module = debugModule(b, target, "library"),
        .use_llvm = false,
        .use_lld = false,
    });

    for (std.enums.values(Linker)) |linker| {
        const use_llvm = linker != .own;
        const use_lld = linker == .lld;
        const library = b.addLibrary(.{
            .name = "numbers",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("numbers.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .use_llvm = use_llvm,
            .use_lld = use_lld,
        });
        const run_dump_library = b.addRunArtifact(dump);
        run_dump_library.addArg("library");
        run_dump_library.addFileArg(library.getEmittedBin());
        // LLD writes a PDB file instead.
        const has_dwarf = linker != .lld and optimize == .debug;
        run_dump_library.expectStdOutEqual(b.fmt(
            \\exports: add answer remainder zero
            \\base relocations: valid
            \\exception table: valid
            \\{s}
            \\
        , .{if (has_dwarf) "add is at numbers.zig:1" else "no DWARF information"}));
        test_step.dependOn(&run_dump_library.step);

        for ([_]bool{ true, false }) |with_resources| {
            const exe = b.addExecutable(.{
                .name = b.fmt("{t}", .{linker}),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("main.zig"),
                    .target = target,
                    .optimize = optimize,
                }),
                .win32_manifest = if (with_resources) b.path("app.manifest") else null,
                .use_llvm = use_llvm,
                .use_lld = use_lld,
            });
            if (with_resources) {
                exe.root_module.addWin32ResourceFile(.{ .file = b.path("first.rc") });
                exe.root_module.addWin32ResourceFile(.{ .file = b.path("second.rc") });
                exe.root_module.addObjectFile(third);
            }
            exe.root_module.addObjectFile(library.getEmittedBin());

            const run_dump = b.addRunArtifact(dump);
            run_dump.addArg("program");
            run_dump.addArtifactArg(exe);
            run_dump.addArg("numbers.dll");
            run_dump.expectStdOutEqual(if (with_resources)
                \\"MYTYPE" "FOO" 1033: typed
                \\10 "FOO" 1033: foo
                \\10 2 1033: second
                \\10 3 1033: third
                \\24 1 1033: <assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0"/>
                \\numbers.dll: add
                \\numbers.dll: answer
                \\numbers.dll: remainder
                \\numbers.dll: zero
                \\
            else
                \\numbers.dll: add
                \\numbers.dll: answer
                \\numbers.dll: remainder
                \\numbers.dll: zero
                \\
            );
            test_step.dependOn(&run_dump.step);

            addRun(b, test_step, exe, library, "numbers.dll", if (with_resources)
                "42 7 2 0 typed foo second third\n"
            else
                "42 7 2 0\n");
        }

        // Windows only sets up thread-local variables of a DLL that has an import table. Without safety
        // checks, these DLLs don't import anything.
        const counter = addCounter(b, target, "thread_local.zig", use_llvm, use_lld);
        const counter_in_c = addCounter(b, target, "counter.zig", use_llvm, use_lld);
        counter_in_c.root_module.addCSourceFile(.{ .file = b.path("counter.c") });
        const constant = addCounter(b, target, "constant.zig", use_llvm, use_lld);
        for ([_]*std.Build.Step.Compile{ counter, counter_in_c, constant }) |dll| {
            const run_dump = b.addRunArtifact(dump);
            run_dump.addArg("imports");
            run_dump.addFileArg(dll.getEmittedBin());
            run_dump.expectStdOutEqual(if (dll == constant) "import table: no\n" else "import table: yes\n");
            test_step.dependOn(&run_dump.step);
        }

        const externs = b.addExecutable(.{
            .name = b.fmt("externs_{t}", .{linker}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("externs.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .use_llvm = use_llvm,
            .use_lld = use_lld,
        });
        for ([_][]const u8{ "-DNAME=first", "-DNAME=second" }) |define| externs.root_module.linkLibrary(
            addLibrary(b, target, optimize, "library.c", &.{ "-ffunction-sections", define }),
        );
        for ([_][]const u8{ "names.s", "symbols.s" }) |path| externs.root_module.addAssemblyFile(b.path(path));
        externs.root_module.addObjectFile(counter.getEmittedBin());
        _ = externs.getEmittedBin();
        test_step.dependOn(&externs.step);
        addRun(b, test_step, externs, counter, "counter.dll",
            \\libraries 2 2
            \\weak 5 true
            \\import true
            \\thread-local 4 5
            \\symbols 3999 5999
            \\
        );

        // The library also has the definition that replaces the weak one.
        const entry = b.addExecutable(.{
            .name = b.fmt("entry_{t}", .{linker}),
            .root_module = b.createModule(.{ .target = target, .optimize = optimize }),
            .use_llvm = use_llvm,
            .use_lld = use_lld,
        });
        entry.entry = .{ .symbol_name = "start" };
        entry.root_module.addCSourceFile(.{ .file = b.path("entry.c") });
        entry.root_module.linkLibrary(addLibrary(b, target, optimize, "entry.c", &.{"-DSTART"}));
        _ = entry.getEmittedBin();
        test_step.dependOn(&entry.step);

        const unwind = b.addExecutable(.{
            .name = b.fmt("unwind_{t}", .{linker}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("unwind.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .use_llvm = use_llvm,
            .use_lld = use_lld,
        });
        addUnwind(b, test_step, dump, unwind);

        // An object from the self-hosted backend.
        const object = b.addObject(.{
            .name = "unwind",
            .root_module = b.createModule(.{
                .root_source_file = b.path("unwind.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .use_llvm = false,
            .use_lld = false,
        });
        const unwind_object = b.addExecutable(.{
            .name = b.fmt("unwind_object_{t}", .{linker}),
            .root_module = b.createModule(.{ .target = target, .optimize = optimize }),
            .use_llvm = use_llvm,
            .use_lld = use_lld,
        });
        unwind_object.root_module.addObject(object);
        for ([_][]const u8{ "kernel32", "ntdll" }) |name| unwind_object.root_module.linkSystemLibrary(name, .{});
        addUnwind(b, test_step, dump, unwind_object);

        for ([_]bool{ false, true }) |strip| {
            const debug_info = b.addLibrary(.{
                .name = "debug_info",
                .linkage = .dynamic,
                .root_module = b.createModule(.{
                    .root_source_file = b.path("debug_info.zig"),
                    .target = target,
                    .optimize = .debug,
                    .strip = strip,
                }),
                .use_llvm = use_llvm,
                .use_lld = use_lld,
            });
            debug_info.root_module.addCSourceFile(.{ .file = b.path("debug_info.cpp"), .flags = &.{"-DNAME=direct"} });
            for ([_][]const u8{ "-DNAME=first", "-DNAME=second" }) |define| debug_info.root_module.linkLibrary(
                addLibrary(b, target, .debug, "debug_info.cpp", &.{define}),
            );
            debug_info.root_module.addObject(debug_object);
            debug_info.root_module.linkLibrary(debug_library);
            for ([_][]const u8{ "kernel32", "ntdll" }) |name| debug_info.root_module.linkSystemLibrary(name, .{});
            const run_dump = b.addRunArtifact(dump);
            run_dump.addArg("symbols");
            run_dump.addFileArg(debug_info.getEmittedBin());
            // With LLD, the rest is in the PDB file.
            run_dump.addArgs(&.{ "*object_pointer", "*library_pointer" });
            if (!use_lld) run_dump.addArgs(&.{ "call", "direct", "first", "second", "shared" });
            run_dump.expectStdOutEqual(if (strip) "no DWARF information\n" else if (use_lld)
                \\function is at debug_object.zig:9
                \\function is at debug_object.zig:9
                \\
            else
                \\function is at debug_object.zig:9
                \\function is at debug_object.zig:9
                \\call is at debug_info.zig:13
                \\direct is at debug_info.cpp:7
                \\first is at debug_info.cpp:7
                \\second is at debug_info.cpp:7
                \\shared is at debug_info.cpp:3
                \\
            );
            test_step.dependOn(&run_dump.step);
        }

        for ([_]*std.Build.Step.Compile{ debug_object, debug_library }) |input| {
            const trace = b.addExecutable(.{
                .name = b.fmt("trace_{s}_{t}", .{ input.name, linker }),
                .root_module = b.createModule(.{ .root_source_file = b.path("trace.zig"), .target = target, .optimize = .debug }),
                .use_llvm = use_llvm,
                .use_lld = use_lld,
            });
            trace.root_module.addObject(debug_object);
            trace.root_module.linkLibrary(debug_library);
            const run = b.addRunArtifact(trace);
            run.addArg(input.name);
            run.skip_foreign_checks = true;
            run.expectExitCode(3);
            run.expectStdErrMatch("debug_object.zig:10:17: 0x");
            run.expectStdErrMatch("trace.zig:");
            test_step.dependOn(&run.step);
        }

        if (use_lld) continue;
        const direct = b.addExecutable(.{
            .name = "direct",
            .root_module = b.createModule(.{
                .root_source_file = b.path("direct.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .use_llvm = use_llvm,
            .use_lld = false,
        });
        direct.root_module.addObjectFile(library.getEmittedBin());
        _ = direct.getEmittedBin();
        direct.expect_errors = .{ .contains = "error: 'answer' is a variable in numbers.dll, so its declaration needs " ++
            "`is_dll_import` or `__declspec(dllimport)`" };
        test_step.dependOn(&direct.step);
    }

    // `windres` makes objects like this one.
    const compile_object = b.addSystemCommand(&.{
        b.graph.zig_exe, "rc", "/:auto-includes", "none", "/:output-format", "coff", "/:target", "x86_64", "--",
    });
    compile_object.addFileArg(b.path("first.rc"));
    const object = compile_object.addOutputFileArg("first.obj");
    for ([_][]const []const u8{ &.{ "-fno-llvm", "-fno-lld" }, &.{ "-fllvm", "-fno-lld" }, &.{ "-fllvm", "-flld" } }) |options| {
        const link = b.addSystemCommand(&.{ b.graph.zig_exe, "build-exe", "-target", "x86_64-windows" });
        link.addArgs(options);
        link.addFileArg(b.path("empty.zig"));
        link.addFileArg(object);
        const run_dump = b.addRunArtifact(dump);
        run_dump.addArg("program");
        run_dump.addFileArg(link.addPrefixedOutputFileArg("-femit-bin=", "object.exe"));
        run_dump.addArg("numbers.dll");
        run_dump.expectStdOutEqual("10 \"FOO\" 1033: foo\n");
        test_step.dependOn(&run_dump.step);
    }

    const duplicate = b.addSystemCommand(&.{
        b.graph.zig_exe, "build-exe", "-target", "x86_64-windows", "-fno-llvm", "-fno-lld",
    });
    duplicate.addFileArg(b.path("empty.zig"));
    duplicate.addFileArg(b.path("first.rc"));
    duplicate.addFileArg(b.addWriteFiles().addCopyFile(b.path("first.rc"), "again.rc"));
    _ = duplicate.addPrefixedOutputFileArg("-femit-bin=", "duplicate.exe");
    duplicate.expectExitCode(1);
    duplicate.expectStdErrMatch("duplicate resource [id: FOO, type: RCDATA");
    test_step.dependOn(&duplicate.step);

    const too_large = b.addSystemCommand(&.{
        b.graph.zig_exe, "build-exe", "-target", "x86_64-windows", "-fno-llvm", "-fno-lld", "-fstrip",
    });
    too_large.addFileArg(b.addWriteFiles().add("large.zig",
        \\export var large: [3 << 30]u8 = undefined;
        \\pub fn main() void {}
        \\
    ));
    _ = too_large.addPrefixedOutputFileArg("-femit-bin=", "large.exe");
    too_large.expectExitCode(1);
    too_large.expectStdErrMatch("error: the program is too large: Windows only supports up to 2 GiB");
    test_step.dependOn(&too_large.step);

    for ([_][2][]const u8{ .{ "text.dll", "not a valid DLL" }, .{ "text.res", "is not a compiled resource file" } }) |case| {
        const invalid = b.addSystemCommand(&.{
            b.graph.zig_exe, "build-exe", "-target", "x86_64-windows", "-fno-llvm", "-fno-lld",
        });
        invalid.addFileArg(b.path("empty.zig"));
        invalid.addFileArg(b.addWriteFiles().add(case[0], "This is only text."));
        _ = invalid.addPrefixedOutputFileArg("-femit-bin=", "invalid.exe");
        invalid.expectExitCode(1);
        invalid.expectStdErrMatch(case[1]);
        test_step.dependOn(&invalid.step);
    }
}

fn debugModule(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("debug_object.zig"),
        .target = target,
        .optimize = .debug,
    });
    const options = b.addOptions();
    options.addOption([]const u8, "name", name);
    module.addOptions("options", options);
    return module;
}

fn addLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    path: []const u8,
    flags: []const []const u8,
) *std.Build.Step.Compile {
    const library = b.addLibrary(.{
        .name = "library",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize }),
        .use_lld = true,
    });
    library.root_module.addCSourceFile(.{ .file = b.path(path), .flags = flags });
    return library;
}

fn addCounter(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    path: []const u8,
    use_llvm: bool,
    use_lld: bool,
) *std.Build.Step.Compile {
    return b.addLibrary(.{
        .name = "counter",
        .linkage = .dynamic,
        .root_module = b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = .fast }),
        .use_llvm = use_llvm,
        .use_lld = use_lld,
    });
}

fn addUnwind(
    b: *std.Build,
    test_step: *std.Build.Step,
    dump: *std.Build.Step.Compile,
    exe: *std.Build.Step.Compile,
) void {
    const run_dump = b.addRunArtifact(dump);
    run_dump.addArg("unwind");
    run_dump.addArtifactArg(exe);
    run_dump.expectStdOutEqual("exception table: valid\nsaved vector registers: yes\n");
    test_step.dependOn(&run_dump.step);

    const run = b.addRunArtifact(exe);
    run.skip_foreign_checks = true;
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}

/// Runs a program next to the DLL that it needs, if the host can.
fn addRun(
    b: *std.Build,
    test_step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    dll: *std.Build.Step.Compile,
    dll_name: []const u8,
    expected: []const u8,
) void {
    const host = &b.graph.host.result;
    if (host.os.tag != .windows or host.cpu.arch != .x86_64) return;
    const files = b.addWriteFiles();
    _ = files.addCopyFile(dll.getEmittedBin(), dll_name);
    const run = std.Build.Step.Run.create(b, b.fmt("run {s}", .{exe.name}));
    run.addFileArg(files.addCopyFile(exe.getEmittedBin(), "main.exe"));
    run.expectStdOutEqual(expected);
    test_step.dependOn(&run.step);
}
