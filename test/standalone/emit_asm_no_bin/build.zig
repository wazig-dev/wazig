const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const optimize: std.builtin.Optimize = .debug;

    const obj = b.addObject(.{
        .name = "main",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .optimize = optimize,
            .target = b.graph.host,
        }),
    });
    _ = obj.getEmittedAsm();
    b.default_step.dependOn(&obj.step);

    test_step.dependOn(&obj.step);

    testC(b, test_step);
}

/// Clang writes the files for a C source file, with and without an object.
fn testC(b: *std.Build, test_step: *std.Build.Step) void {
    for ([_]bool{ false, true }) |emit_bin| {
        const obj = b.addObject(.{ .name = "add", .root_module = b.createModule(.{ .target = b.graph.host }) });
        obj.root_module.addCSourceFile(.{ .file = b.path("add.c") });
        check(b, test_step, obj.getEmittedAsm(), "add_numbers:");
        check(b, test_step, obj.getEmittedLlvmIr(), "@add_numbers(");
        check(b, test_step, obj.getEmittedLlvmBc(), "BC\xc0\xde");
        if (emit_bin) check(b, test_step, obj.getEmittedBin(), "add_numbers");
    }

    const exe = b.addExecutable(.{ .name = "add", .root_module = b.createModule(.{ .target = b.graph.host }) });
    exe.root_module.addCSourceFile(.{ .file = b.path("add.c") });
    check(b, test_step, exe.getEmittedAsm(), "add_numbers:");

    const add = b.path("add.c");
    const other = b.path("other.c");
    const assembly = b.path("empty.s");

    // The second command finds the files of the first one in the cache. The others compile the same C file, but
    // need other files, or the same files with other names. Only this target can link several files to an object.
    const main = b.path("main.zig");
    var previous: ?*std.Build.Step = null;
    for ([_]struct { []const []const u8, []const std.Build.LazyPath, []const u8, []const u8 }{
        .{ &.{ "--name", "named", "-fno-emit-bin", "-femit-llvm-ir" }, &.{add}, "named.ll", "@add_numbers(" },
        .{ &.{ "--name", "named", "-fno-emit-bin", "-femit-llvm-ir" }, &.{add}, "named.ll", "@add_numbers(" },
        .{ &.{ "--name", "add", "-femit-asm=add.s" }, &.{ main, add }, "add.o", "add_numbers" },
        .{ &.{"-femit-asm=add.s"}, &.{add}, "add.s", "add_numbers:" },
        .{ &.{ "--name", "named" }, &.{add}, "named.o", "add_numbers" },
        .{ &.{ "--name", "named" }, &.{ main, add }, "named.o", "add_numbers" },
    }) |item| {
        const args, const files, const name, const text = item;
        const run = addCommand(b, "build-obj", args, files);
        run.addArgs(&.{ "-target", "x86_64-linux" });
        run.expectExitCode(0);
        if (previous) |step| run.step.dependOn(step);
        previous = &run.step;
        const check_file = b.addCheckFile(run.cwd.?.path(b, name), .{ .expected_matches = &.{text} });
        check_file.step.dependOn(&run.step);
        test_step.dependOn(&check_file.step);
    }
    const stdout = addCommand(b, "build-obj", &.{ "-fno-emit-bin", "-femit-asm=-" }, &.{add});
    stdout.expectStdOutMatch("add_numbers:");
    test_step.dependOn(&stdout.step);

    // `x.ll` is also the default name of the output.
    const llvm_ir = b.addObject(.{ .name = "x", .root_module = b.createModule(.{ .target = b.graph.host }) });
    llvm_ir.root_module.addCSourceFile(.{ .file = add });
    const folder = b.addWriteFiles();
    _ = folder.addCopyFile(llvm_ir.getEmittedLlvmIr(), "x.ll");
    for ([_]bool{ false, true }) |is_absolute| {
        const overwrite = addCommand(b, "build-obj", &.{ "-fno-emit-bin", "-femit-llvm-ir" }, &.{});
        overwrite.addFileArg2(folder.getDirectory().path(b, "x.ll"), .{ .make_absolute = is_absolute });
        overwrite.setCwd(folder.getDirectory());
        expectFailure(test_step, overwrite, "the output file \"x.ll\" is also an input file");
    }

    for ([_]struct { []const std.Build.LazyPath, []const u8 }{
        .{ &.{ add, other }, "several C source files" },
        .{ &.{assembly}, "an assembly file" },
    }) |item| {
        const files, const source = item;
        const error_only = addCommand(b, "build-lib", &.{ "--name", "x", "-fno-emit-bin", "-femit-asm" }, files);
        expectFailure(test_step, error_only, b.fmt("error: cannot write the assembly or LLVM IR of {s}", .{source}));

        const with_bin = addCommand(b, "build-lib", &.{ "--name", "x", "-femit-asm" }, files);
        with_bin.expectStdErrMatch(b.fmt("warning: the assembly or LLVM IR of {s} is not written", .{source}));
        with_bin.expectExitCode(0);
        test_step.dependOn(&with_bin.step);
    }
}

fn addCommand(
    b: *std.Build,
    command: []const u8,
    args: []const []const u8,
    files: []const std.Build.LazyPath,
) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{ b.graph.zig_exe, command });
    run.addArgs(args);
    for (files) |file| run.addFileArg(file);
    run.setCwd(b.tmpPath());
    return run;
}

fn expectFailure(test_step: *std.Build.Step, run: *std.Build.Step.Run, message: []const u8) void {
    run.expectStdErrMatch(message);
    run.expectExitCode(1);
    test_step.dependOn(&run.step);
}
fn check(b: *std.Build, test_step: *std.Build.Step, file: std.Build.LazyPath, expected: []const u8) void {
    test_step.dependOn(&b.addCheckFile(file, .{ .expected_matches = &.{expected} }).step);
}
