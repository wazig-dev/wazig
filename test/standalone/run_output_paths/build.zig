const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const create_file_exe = b.addExecutable(.{
        .name = "create_file",
        .root_module = b.createModule(.{
            .root_source_file = b.path("create_file.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const create_first = b.addRunArtifact(create_file_exe);
    const first_dir = create_first.addOutputDirectoryArg("first");
    create_first.addArg("hello1.txt");
    test_step.dependOn(&b.addCheckFile(first_dir.path(b, "hello1.txt"), .{ .expected_matches = &.{
        std.fs.path.sep_str ++
            \\first
            \\hello1.txt
            \\Hello, world!
            \\
        ,
    } }).step);

    const create_second = b.addRunArtifact(create_file_exe);
    const second_dir = create_second.addPrefixedOutputDirectoryArg("--dir=", "second");
    create_second.addArg("hello2.txt");
    test_step.dependOn(&b.addCheckFile(second_dir.path(b, "hello2.txt"), .{ .expected_matches = &.{
        std.fs.path.sep_str ++
            \\second
            \\hello2.txt
            \\Hello, world!
            \\
        ,
    } }).step);

    addStepsWithSideEffects(b, test_step);
    addCachedSteps(b, test_step);
}

/// Steps that only differ in an input file, whose outputs have the same names.
fn addStepsWithSideEffects(b: *std.Build, test_step: *std.Build.Step) void {
    // Each output is checked after all programs are done, because one could overwrite the output of another one.
    const all_done = b.step("run-all", "Run all programs with side effects");
    const copy_exes = [_]*std.Build.Step.Compile{ addCopyExe(b, "1"), addCopyExe(b, "2") };
    const files = b.addWriteFiles();
    for ([_][]const u8{ "1", "2" }, copy_exes) |name, other_exe| {
        const source = b.path(b.fmt("input{s}.txt", .{name}));

        const generate = addCopy(b, copy_exes[0]);
        generate.addFileArg(source);
        const generated = generate.addOutputFileArg("output.txt");

        const from_source = addCopy(b, copy_exes[0]);
        from_source.addFileArg(source);
        const from_step = addCopy(b, copy_exes[0]);
        from_step.addFileArg(generated);
        const from_folder = addCopy(b, copy_exes[0]);
        from_folder.addFileArg(files.add(b.fmt("{s}/input.txt", .{name}), b.fmt("input {s}\n", .{name})));
        const from_stdin = addCopy(b, copy_exes[0]);
        from_stdin.addArg("-");
        from_stdin.setStdIn(.{ .lazy_path = source });
        // Only the program is another one.
        const program = addCopy(b, other_exe);
        program.addArg("name");

        for ([_]*std.Build.Step.Run{ from_source, from_step, from_folder, from_stdin, program }) |run| {
            const outputs = [_]std.Build.LazyPath{
                run.addOutputFileArg("output.txt"),
                run.addOutputDirectoryArg("folder").path(b, "output.txt"),
                run.captureStdOut(.{}),
                run.captureStdErr(.{}),
            };
            all_done.dependOn(&run.step);
            for (outputs) |output| {
                const check = b.addCheckFile(output, .{
                    .expected_exact = if (run == program) name else b.fmt("input {s}\n", .{name}),
                });
                check.step.dependOn(all_done);
                test_step.dependOn(&check.step);
            }
        }
    }
}

/// Steps that only differ in something else than their arguments and files.
fn addCachedSteps(b: *std.Build, test_step: *std.Build.Step) void {
    const copy_exe = addCopyExe(b, "3");
    const source = b.path("input1.txt");
    for ([_]struct { []const u8, []const u8 }{
        .{ "-", "input 1\n" },
        .{ "-", "" },
        .{ "environment", "inherited" },
        .{ "environment", "cleared" },
    }) |case| {
        const arg, const expected = case;
        const run = b.addRunArtifact(copy_exe);
        run.addArg(arg);
        if (std.mem.eql(u8, expected, "input 1\n")) run.setStdIn(.{ .lazy_path = source });
        if (std.mem.eql(u8, expected, "")) run.addFileInput(source);
        if (std.mem.eql(u8, expected, "cleared")) run.clearEnvironment();
        const output = run.addOutputFileArg("output.txt");
        test_step.dependOn(&b.addCheckFile(output, .{ .expected_exact = expected }).step);
    }
}

fn addCopyExe(b: *std.Build, name: []const u8) *std.Build.Step.Compile {
    const options = b.addOptions();
    options.addOption([]const u8, "name", name);
    const exe = b.addExecutable(.{
        .name = "copy",
        .root_module = b.createModule(.{ .root_source_file = b.path("copy.zig"), .target = b.graph.host }),
    });
    exe.root_module.addOptions("options", options);
    return exe;
}

fn addCopy(b: *std.Build, exe: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(exe);
    run.has_side_effects = true;
    return run;
}
