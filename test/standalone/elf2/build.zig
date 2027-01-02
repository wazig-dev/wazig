pub fn build(b: *Build) void {
    const test_step = b.step("test", "Test our own ELF linkers");
    b.default_step = test_step;

    if (b.graph.host.result.cpu.arch == .x86_64 and b.graph.host.result.os.tag == .linux) {
        addOne(b, test_step, b.graph.host, false, .static, false, false, "elf2-hello-native-selfhosted-static");
        addOne(b, test_step, b.graph.host, false, .dynamic, false, false, "elf2-hello-native-selfhosted-dynamic");
        addOne(b, test_step, b.graph.host, false, .static, true, false, "elf2-hello-native-selfhosted-static-pie");
        addOne(b, test_step, b.graph.host, false, .dynamic, true, false, "elf2-hello-native-selfhosted-dynamic-pie");
        addOne(b, test_step, b.graph.host, true, .static, false, false, "elf2-hello-native-llvm-static");
        addOne(b, test_step, b.graph.host, true, .dynamic, false, false, "elf2-hello-native-llvm-dynamic");
        for ([_]bool{ false, true }) |use_llvm| addDynamic(b, test_step, b.graph.host, use_llvm);
        for ([_]bool{ false, true }) |use_llvm| addThreadLocal(b, test_step, b.graph.host, .dynamic, use_llvm, true);
        addExports(b, test_step, b.graph.host, .debug, true);
        addExports(b, test_step, b.graph.host, .fast, false);
    }

    const x86_64_linux_target: Build.ResolvedTarget = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
    });
    addOne(b, test_step, x86_64_linux_target, false, .static, false, false, "elf2-hello-selfhosted-static");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, false, "elf2-hello-selfhosted-static-pie");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, false, "elf2-hello-llvm-static");
    addOne(b, test_step, x86_64_linux_target, false, .static, false, true, "elf2-hello-selfhosted-static-libc");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, true, "elf2-hello-selfhosted-static-libc-pie");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, true, "elf2-hello-llvm-static-libc");

    addArchives(b, test_step, x86_64_linux_target);
    for ([_]bool{ false, true }) |use_new_linker| for ([_]bool{ false, true }) |use_llvm| for ([_]bool{ false, true }) |pie|
        addSections(b, test_step, x86_64_linux_target, use_new_linker, use_llvm, pie);
    addObjects(b, test_step, x86_64_linux_target);
    addUpdatedObject(b, test_step, x86_64_linux_target);
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .riscv64 }) |cpu_arch| addStack(b, test_step, false, cpu_arch);
    for ([_]std.Target.Cpu.Arch{ .x86_64, .loongarch64, .sparc64 }) |cpu_arch| addStack(b, test_step, true, cpu_arch);
    addExecutableStack(b, test_step, x86_64_linux_target);

    for ([_]bool{ false, true }) |use_new_linker| for ([_]bool{ false, true }) |pie| {
        addWeakExterns(b, test_step, x86_64_linux_target, .static, use_new_linker, pie);
        if (b.graph.host.result.cpu.arch == .x86_64 and b.graph.host.result.os.tag == .linux)
            addWeakExterns(b, test_step, b.graph.host, .dynamic, use_new_linker, pie);
    };
    addStaticExports(b, test_step);
    for ([_]bool{ false, true }) |use_llvm| addStackTrace(b, test_step, x86_64_linux_target, use_llvm);
    for ([_]bool{ false, true }) |use_llvm| addConstructors(b, test_step, x86_64_linux_target, use_llvm);

    for ([_]bool{ false, true }) |use_llvm| for ([_]bool{ false, true }) |pie|
        addThreadLocal(b, test_step, x86_64_linux_target, .static, use_llvm, pie);
    for ([_]std.Target.Cpu.Arch{ .loongarch64, .sparc64 }) |cpu_arch| {
        const target = b.resolveTargetQuery(.{ .cpu_arch = cpu_arch, .os_tag = .linux });
        addThreadLocal(b, test_step, target, .static, true, false);
    }
    addThreadLocalOffset(b, test_step);

    addSectionFlags(b, test_step, x86_64_linux_target);
    addImageBase(b, test_step, x86_64_linux_target);
    addLarge(b, test_step, x86_64_linux_target);
    for ([_]std.Target.Cpu.Arch{ .x86_64, .loongarch64 }) |cpu_arch| addPlt(b, test_step, cpu_arch);
}

fn addImageBase(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const exe = b.addExecutable(.{
        .name = "elf2-image-base",
        .root_module = b.createModule(.{
            .root_source_file = b.path("image_base.zig"),
            .target = target,
            .optimize = .debug,
        }),
    });
    exe.use_new_linker = true;
    exe.use_llvm = false;
    exe.image_base = 0x10000000;

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// Most relocations only reach 2 GiB, so the linker can't keep much free space after a large segment.
fn addLarge(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const exe = b.addExecutable(.{
        .name = "elf2-large",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
        .linkage = .static,
    });
    exe.use_new_linker = true;
    exe.root_module.addCSourceFile(.{ .file = b.path("large/main.c") });

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("0 7\n");
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// For example, constant pointers need a writable section with `-fPIC`, and a read-only one without.
fn addSectionFlags(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    var objects: [2]*Build.Step.Compile = undefined;
    for (&objects, [_][]const u8{ "read_only", "writable" }, [_]bool{ false, true }) |*object, name, pic| {
        object.* = b.addObject(.{
            .name = name,
            .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true, .pic = pic }),
        });
        object.*.root_module.addCSourceFile(.{ .file = b.path(b.fmt("flags/{s}.c", .{name})) });
    }

    for ([_][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |order| for ([_]enum { exe, pie, object }{ .exe, .pie, .object }) |mode| {
        const exe = b.addExecutable(.{
            .name = b.fmt("elf2-flags-{t}-{s}-first", .{ mode, objects[order[0]].name }),
            .root_module = b.createModule(.{
                .root_source_file = b.path("flags/main.zig"),
                .target = target,
                .optimize = .debug,
                .link_libc = true,
            }),
            .linkage = .static,
        });
        exe.use_llvm = false;
        exe.use_new_linker = true;
        exe.pie = mode == .pie;
        const user = if (mode == .object) user: {
            const combined = b.addObject(.{
                .name = "combined",
                .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
            });
            combined.use_new_linker = true;
            exe.root_module.addObject(combined);
            break :user combined;
        } else exe;
        for (order) |i| user.root_module.addObject(objects[i]);

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        run.expectStdOutEqual("zig 2 301, pointers 21 21, zeros 3 8, code 7 true\n");
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    };

    const conflict_in_c = b.addExecutable(.{
        .name = "elf2-flags-conflict-c",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
        .linkage = .static,
    });
    conflict_in_c.root_module.addObject(objects[1]);
    conflict_in_c.root_module.addCSourceFile(.{ .file = b.path("flags/conflict.c") });
    conflict_in_c.expect_errors = .{ .contains = "error: flags of section 'code' conflict with other inputs" };
    const conflict_in_zig = b.addExecutable(.{
        .name = "elf2-flags-conflict-zig",
        .root_module = b.createModule(.{ .root_source_file = b.path("flags/conflict.zig"), .target = target, .optimize = .debug }),
    });
    conflict_in_zig.expect_errors = .{
        .contains = "error: 'conflict.variable' conflicts with other contents of section '.text'",
    };
    for ([_]*Build.Step.Compile{ conflict_in_c, conflict_in_zig }) |exe| {
        exe.use_llvm = false;
        exe.use_new_linker = true;
        _ = exe.getEmittedBin(); // otherwise, nothing links it
        test_step.dependOn(&exe.step);
    }
}

/// The initial values of thread-local variables can have addresses, which are different for each start of a PIE.
fn addThreadLocal(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    link_mode: std.lang.LinkMode,
    use_llvm: bool,
    pie: bool,
) void {
    const exe = b.addExecutable(.{
        .name = b.fmt("elf2-threadlocal-{t}-{t}-{s}{s}", .{
            target.result.cpu.arch,
            link_mode,
            if (use_llvm) "llvm" else "selfhosted",
            if (pie) "-pie" else "",
        }),
        .root_module = b.createModule(.{
            .root_source_file = b.path("threadlocal/main.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = link_mode == .dynamic,
        }),
        .linkage = link_mode,
    });
    exe.use_new_linker = true;
    exe.use_llvm = use_llvm;
    exe.pie = pie;

    const expected_stdout =
        \\1122334455667788 0, 5 6 7 eight 6 5 6, 9 true, 5
        \\1122334455667788 0, 5 6 7 eight 6 5 6, 9 true, 5
        \\1 1, 6 6 7 changed 6 6 6, 1 true, 6
        \\
    ;
    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual(expected_stdout);
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
    addHeadersCheck(b, test_step, exe);
    if (target.result.cpu.arch == .x86_64) addStripped(b, test_step, exe, expected_stdout);
}

/// GNU strip makes new program headers from the sections, but the program must stay the same.
fn addStripped(b: *Build, test_step: *Build.Step, exe: *Build.Step.Compile, expected_stdout: []const u8) void {
    if (b.graph.host.result.cpu.arch != .x86_64 or b.graph.host.result.os.tag != .linux) return;
    // Only GNU strip has this name.
    const strip_path = b.findProgram(.{ .names = &.{"x86_64-linux-gnu-strip"} }) orelse return;
    const strip = b.addSystemCommand(&.{ strip_path, "-o" });
    const stripped = strip.addOutputFileArg(exe.name);
    strip.addArtifactArg(exe);
    strip.expectExitCode(0);

    const run = Build.Step.Run.create(b, b.fmt("run stripped {s}", .{exe.name}));
    run.addFileArg(stripped);
    run.expectExitCode(0);
    run.expectStdOutEqual(expected_stdout);
    test_step.dependOn(&run.step);
}

/// Older systems only find the program headers, and with them the thread-local variables, in the first segment.
/// GNU strip and objcopy need sections at the start and end of some segments.
fn addHeadersCheck(b: *Build, test_step: *Build.Step, compile: *Build.Step.Compile) void {
    const check = b.addExecutable(.{
        .name = "check-headers",
        .root_module = b.createModule(.{ .root_source_file = b.path("headers/check.zig"), .target = b.graph.host }),
    });
    const run = b.addRunArtifact(check);
    run.addArtifactArg(compile);
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}

/// Only checks the file.
fn addThreadLocalOffset(b: *Build, test_step: *Build.Step) void {
    const exe = b.addExecutable(.{
        .name = "elf2-threadlocal-offset",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .loongarch64, .os_tag = .linux }),
            .optimize = .fast,
        }),
        .linkage = .static,
    });
    exe.use_new_linker = true;
    exe.root_module.addCSourceFile(.{ .file = b.path("threadlocal/loongarch64.c") });

    const check = b.addExecutable(.{
        .name = "check-threadlocal",
        .root_module = b.createModule(.{ .root_source_file = b.path("threadlocal/check.zig"), .target = b.graph.host }),
    });
    const run = b.addRunArtifact(check);
    run.addArtifactArg(exe);
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}

/// Only checks the file, so it does not need the shared libc.
fn addPlt(b: *Build, test_step: *Build.Step, cpu_arch: std.Target.Cpu.Arch) void {
    const exe = b.addExecutable(.{
        .name = b.fmt("elf2-plt-{t}", .{cpu_arch}),
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = cpu_arch, .os_tag = .linux, .abi = .musl }),
            .optimize = .debug,
            .link_libc = true,
            // The linker does not support thread-local variables of position-independent code for LoongArch.
            .sanitize_c = .off,
        }),
        .linkage = .dynamic,
    });
    exe.use_new_linker = true;
    exe.link_z_lazy = true;
    exe.root_module.addCSourceFile(.{ .file = b.path("plt/main.c") });

    const check = b.addExecutable(.{
        .name = "check-plt",
        .root_module = b.createModule(.{ .root_source_file = b.path("plt/check.zig"), .target = b.graph.host }),
    });
    const run = b.addRunArtifact(check);
    run.addArtifactArg(exe);
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}

/// Object files of the new linker are for other linkers, too.
fn addObjects(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const c_object = b.addObject(.{
        .name = "object-c",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
    });
    c_object.use_new_linker = true;
    c_object.root_module.addCSourceFile(.{ .file = b.path("objects/object.c"), .flags = &.{"-fcommon"} });

    const zig_object = b.addObject(.{
        .name = "object-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("objects/object.zig"),
            .target = target,
            .optimize = .debug,
        }),
    });
    zig_object.use_llvm = false;
    zig_object.use_new_linker = true;

    for ([_]bool{ false, true }) |use_lld| {
        const exe = b.addExecutable(.{
            .name = if (use_lld) "elf2-objects-lld" else "elf2-objects",
            .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
            .linkage = .static,
        });
        if (use_lld) exe.use_lld = true else exe.use_new_linker = true;
        exe.root_module.addCSourceFile(.{ .file = b.path("objects/main.c"), .flags = &.{"-fcommon"} });
        exe.root_module.addObject(c_object);
        exe.root_module.addObject(zig_object);

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        run.expectStdOutEqual("order 1 2, common 5, sum 7\n");
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    }
}

/// GNU ld makes the stack of a program executable if one of its object files has no `.note.GNU-stack` section.
fn addStack(b: *Build, test_step: *Build.Step, use_new_linker: bool, cpu_arch: std.Target.Cpu.Arch) void {
    const check = b.addExecutable(.{
        .name = "check-stack",
        .root_module = b.createModule(.{ .root_source_file = b.path("stack/check.zig"), .target = b.graph.host }),
    });
    for ([_]enum { object, library, exe }{ .object, .library, .exe }) |kind| for ([_]enum {
        none,
        missing,
        executable,
        unusual, // type and flags
    }{ .none, .missing, .executable, .unusual }) |assembly| {
        if (assembly != .none and cpu_arch != .x86_64) continue;
        if (assembly == .unusual and kind != .object) continue;
        const name = b.fmt("{s}-stack-{t}-{t}-{t}", .{ if (use_new_linker) "elf2" else "elf", cpu_arch, kind, assembly });
        const module = b.createModule(.{
            .root_source_file = b.path(if (kind == .exe) "hello.zig" else "objects/object.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = cpu_arch, .os_tag = .linux }),
            .optimize = .debug,
        });
        const compile = switch (kind) {
            .object => b.addObject(.{ .name = name, .root_module = module }),
            .library => b.addLibrary(.{ .name = name, .root_module = module, .linkage = .static }),
            .exe => b.addExecutable(.{ .name = name, .root_module = module, .linkage = .static }),
        };
        compile.use_lld = false;
        compile.use_new_linker = use_new_linker;
        switch (assembly) {
            .none => {},
            else => module.addAssemblyFile(b.path(b.fmt("stack/{t}.s", .{assembly}))),
        }
        if (kind == .exe and assembly == .executable) {
            compile.expect_errors = .{ .contains = "error: object file requires an executable stack; use -z execstack" };
            _ = compile.getEmittedBin(); // otherwise, nothing links it
            test_step.dependOn(&compile.step);
            continue;
        }

        const run = b.addRunArtifact(check);
        run.addArtifactArg(compile);
        run.expectStdOutEqual(switch (kind) {
            .object, .exe => switch (assembly) {
                .none, .missing => "not executable\n",
                .executable, .unusual => "executable\n",
            },
            .library => library: {
                const input = switch (assembly) {
                    // For these, LLVM makes an object file, and the new linker adds its own one.
                    .none => if (use_new_linker and cpu_arch != .x86_64) "not executable\n" else "",
                    .missing, .executable => b.fmt("{t}\n", .{assembly}),
                    .unusual => unreachable,
                };
                break :library if (use_new_linker)
                    b.fmt("{s}not executable\n", .{input})
                else
                    b.fmt("not executable\n{s}", .{input});
            },
        });
        test_step.dependOn(&run.step);
    };
}

/// With `-z execstack`, every linker accepts an object file that requires an executable stack.
fn addExecutableStack(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    for ([_]enum { old, new, lld }{ .old, .new, .lld }) |linker| {
        const exe = b.addExecutable(.{
            .name = b.fmt("elf-executable-stack-{t}", .{linker}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("stack/main.zig"),
                .target = target,
                .optimize = .debug,
            }),
            .linkage = .static,
        });
        exe.use_llvm = linker == .lld;
        exe.use_lld = linker == .lld;
        exe.use_new_linker = linker == .new;
        exe.link_z_execstack = true;
        exe.root_module.addAssemblyFile(b.path("stack/executable.s"));

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    }
}

/// An incremental update must leave an object file that other linkers and debuggers understand.
fn addUpdatedObject(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const update = b.addExecutable(.{
        .name = "update-object",
        .root_module = b.createModule(.{ .root_source_file = b.path("updates/main.zig"), .target = b.graph.host }),
    });
    const run_update = b.addRunArtifact(update);
    run_update.addFileArg(.zig_exe);
    run_update.addDirectoryArg(.zig_lib);
    const object = run_update.addOutputFileArg("object.o");
    run_update.setCwd(b.tmpPath());

    for ([_]bool{ false, true }) |use_lld| {
        const exe = b.addExecutable(.{
            .name = if (use_lld) "elf2-updated-object-lld" else "elf2-updated-object",
            .root_module = b.createModule(.{
                .root_source_file = b.path("updates/use.zig"),
                .target = target,
                .optimize = .debug,
                .link_libc = true, // for `__tls_get_addr`
            }),
            .linkage = .static,
        });
        exe.use_llvm = use_lld;
        if (use_lld) exe.use_lld = true else exe.use_new_linker = true;
        exe.root_module.addObjectFile(object);

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        run.expectStdErrMatch("object.zig:11:");
        run.expectStdErrMatch("use.zig:10:");
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    }
}

/// A program can use a section as an array, so it must not contain anything else.
fn addSections(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    use_new_linker: bool,
    use_llvm: bool,
    pie: bool,
) void {
    const exe = b.addExecutable(.{
        .name = b.fmt("{s}-sections-{s}{s}", .{
            if (use_new_linker) "elf2" else "elf",
            if (use_llvm) "llvm" else "selfhosted",
            if (pie) "-pie" else "",
        }),
        .root_module = b.createModule(.{
            .root_source_file = b.path("sections/main.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = true,
        }),
        .linkage = .static,
    });
    exe.use_llvm = use_llvm;
    exe.use_lld = false;
    exe.use_new_linker = use_new_linker;
    exe.pie = pie;
    exe.root_module.addCSourceFiles(.{ .files = &.{ "sections/first.c", "sections/second.c" } });

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("5 entries 351, numbers 16846022, counters 38 true, aligned true, missing false\n");
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);

    const check = b.addExecutable(.{
        .name = "check",
        .root_module = b.createModule(.{ .root_source_file = b.path("sections/check.zig"), .target = b.graph.host }),
    });
    const run_check = b.addRunArtifact(check);
    run_check.addArtifactArg(exe);
    run_check.expectExitCode(0);
    test_step.dependOn(&run_check.step);
}

/// A weak extern is null if nothing defines it. Only the dynamic linker knows about all shared libraries.
fn addWeakExterns(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    link_mode: std.lang.LinkMode,
    use_new_linker: bool,
    pie: bool,
) void {
    const Definitions = enum { none, in_library_of_library, in_library };
    for (std.enums.values(Definitions)) |definitions| {
        const has_definitions = definitions != .none;
        if (has_definitions and link_mode == .static) continue;
        const exe = b.addExecutable(.{
            .name = b.fmt("elf-weak-{t}{s}{s}-{t}", .{
                link_mode,
                if (pie) "-pie" else "",
                if (use_new_linker) "-new" else "",
                definitions,
            }),
            .root_module = b.createModule(.{
                .root_source_file = b.path("weak/main.zig"),
                .target = target,
                .optimize = .debug,
                .link_libc = true,
            }),
            .linkage = link_mode,
        });
        exe.use_llvm = false;
        exe.use_new_linker = use_new_linker;
        exe.pie = pie;
        exe.root_module.addCSourceFile(.{
            .file = b.path("weak/use.c"),
            // Optimized code calls the function without a pointer to it.
            .flags = if (has_definitions) &.{ "-O2", "-DHAS_LIBRARY" } else &.{"-O2"},
        });
        if (has_definitions) {
            const defining_library = addSharedLibrary(b, target, "definitions");
            const library = addSharedLibrary(b, target, "library");
            library.root_module.linkLibrary(defining_library);
            exe.root_module.linkLibrary(library);
            if (definitions == .in_library) exe.root_module.linkLibrary(defining_library);
        }
        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        run.expectStdOutEqual(if (has_definitions) "7 8 null 7 8 10\n" else "null null null null null -1\n");
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    }
}

fn addSharedLibrary(b: *Build, target: Build.ResolvedTarget, name: []const u8) *Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = name,
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
        .linkage = .dynamic,
    });
    lib.root_module.addCSourceFile(.{ .file = b.path(b.fmt("weak/{s}.c", .{name})) });
    return lib;
}

/// Of a static library, a program only contains what it needs.
fn addArchives(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const exe = b.addExecutable(.{
        .name = "elf2-archives",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
        .linkage = .static,
    });
    exe.use_new_linker = true;
    exe.root_module.addCSourceFiles(.{ .files = &.{ "archives/main.c", "archives/common.c" }, .flags = &.{"-fcommon"} });
    for ([_][]const []const u8{
        &.{"archives/first.c"},
        &.{ "archives/second_unneeded.c", "archives/second.c" },
    }, [_][]const u8{ "first", "second" }) |files, name| {
        const lib = b.addLibrary(.{
            .name = name,
            .root_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true }),
            .linkage = .static,
        });
        lib.root_module.addCSourceFiles(.{ .files = files, .flags = &.{"-fcommon"} });
        exe.root_module.linkLibrary(lib);
    }

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("1 2 0\n1 5 0 0.5\n");
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

fn addOne(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    use_llvm: bool,
    link_mode: std.lang.LinkMode,
    pie: bool,
    force_link_libc: bool,
    name: []const u8,
) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("hello.zig"),
        .target = target,
        .optimize = .debug,
        .link_libc = link_mode == .dynamic or force_link_libc,
    });
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = mod,
        .linkage = link_mode,
    });
    exe.use_new_linker = true;
    exe.use_llvm = use_llvm;
    if (pie) exe.pie = true;

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("Hello, World!\n");
    run.skip_foreign_checks = true;

    test_step.dependOn(&run.step);
}

/// The priority of constructors counts first, and then the order of the files.
fn addConstructors(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget, use_llvm: bool) void {
    const exe = b.addExecutable(.{
        .name = if (use_llvm) "elf2-constructors-llvm" else "elf2-constructors-selfhosted",
        .root_module = b.createModule(.{
            .root_source_file = b.path("constructors/main.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = true,
        }),
        .linkage = .static,
    });
    exe.use_llvm = use_llvm;
    exe.use_new_linker = true;
    exe.root_module.addCSourceFiles(.{ .files = &.{ "constructors/first.c", "constructors/second.c" } });

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("101 102 103 104 first second zig main end\n");
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// Uses a variable of libc, and a library that is not linked with libc.
fn addDynamic(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget, use_llvm: bool) void {
    const library = b.addLibrary(.{
        .name = "without-libc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("dynamic/library.zig"),
            .target = target,
            .optimize = .debug,
        }),
        .linkage = .dynamic,
    });
    const exe = b.addExecutable(.{
        .name = if (use_llvm) "elf2-dynamic-llvm" else "elf2-dynamic-selfhosted",
        .root_module = b.createModule(.{
            .root_source_file = b.path("dynamic/main.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = true,
        }),
        .linkage = .dynamic,
    });
    for ([_]*Build.Step.Compile{ library, exe }) |compile| {
        compile.use_llvm = use_llvm;
        compile.use_new_linker = true;
        addHeadersCheck(b, test_step, compile);
    }
    exe.root_module.linkLibrary(library);

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("environ 1, library 5 39\n");
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
    addStripped(b, test_step, exe, "environ 1, library 5 39\n");
}

/// Without unused sections, a library still has what it exports, and a program what its libraries and plugins need.
/// The old linker is the only one of our own that removes unused sections.
fn addExports(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    optimize: std.lang.OptimizeMode,
    rdynamic: bool,
) void {
    const library = b.addLibrary(.{
        .name = "exports",
        .root_module = b.createModule(.{
            .root_source_file = b.path("exports/library.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .linkage = .dynamic,
    });
    library.root_module.addCSourceFile(.{ .file = b.path("exports/library.c") });
    const exe = b.addExecutable(.{
        .name = b.fmt("elf-exports-{t}", .{optimize}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("exports/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .linkage = .dynamic,
    });
    exe.rdynamic = rdynamic;
    exe.root_module.linkLibrary(library);
    for ([_]*Build.Step.Compile{ library, exe }) |compile| {
        compile.use_llvm = true;
        compile.use_lld = false;
        compile.use_new_linker = false;
        compile.link_gc_sections = true;
        compile.link_function_sections = true;
    }

    const run = b.addRunArtifact(exe);
    run.addArtifactArg(library);
    run.expectExitCode(0);
    run.expectStdOutEqual(b.fmt("zig 1 2, c 3 4 5 6 7 8, unused 0, plugins {d}\n", .{@as(u8, if (rdynamic) 9 else 0)}));
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// Nothing can look for the exports of a static program, so it must not keep what it does not need of libc. For
/// riscv64, the old linker can't even link all of that.
fn addStaticExports(b: *Build, test_step: *Build.Step) void {
    const exe = b.addExecutable(.{
        .name = "elf-exports-static-pie",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = .riscv64, .os_tag = .linux, .abi = .musl }),
            .optimize = .fast,
            .link_libc = true,
        }),
        .linkage = .static,
    });
    exe.root_module.addCSourceFile(.{ .file = b.path("plt/main.c") });
    exe.use_llvm = true;
    exe.use_lld = false;
    exe.use_new_linker = false;
    exe.pie = true;
    exe.rdynamic = true;

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("42 =b\n");
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// The debug information has unused space between units, which readers must skip.
fn addStackTrace(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget, use_llvm: bool) void {
    const exe = b.addExecutable(.{
        .name = if (use_llvm) "elf2-trace-llvm" else "elf2-trace-selfhosted",
        .root_module = b.createModule(.{
            .root_source_file = b.path("trace/main.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = true,
        }),
        .linkage = .static,
    });
    exe.use_llvm = use_llvm;
    exe.use_new_linker = true;
    exe.root_module.addCSourceFile(.{ .file = b.path("trace/call.c") });

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdErrMatch("main.zig:6:");
    run.expectStdErrMatch("call.c:2:");
    run.expectStdErrMatch("main.zig:10:");
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

const std = @import("std");
const Build = std.Build;
