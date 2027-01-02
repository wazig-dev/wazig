//! `zig build --watch` starts a new update when a source file changes, even if the compiler crashed
//! or refused its arguments. So does the build server (`zig build --listen=-`) if its client asks for
//! it. `compiler.zig` is in place of the compiler, and `main.zig` changes the source files.
//!
//! The test `library` uses the real compiler. A program gets the new code of a library and an object.
//! The test `old_linker` also has C files. The test `macho` is for macOS, and does not run the program. In
//! the test `run`, a program runs before and after it is installed, also if a file of `findProgramLazy`
//! changes. In the test `wit`, the WIT files of a component change.
//!
//! In the test `new_inputs`, files change while a build runs that uses them for the first time. In the test
//! `configuration`, `build.zig` has an error, at the start and later. In the test `saves`, somebody saves a file again
//! and again, each time right after the last output. In the test `in_turn`, a step changes one of its inputs each time.
//!
//! In the test `refused`, `zig build` shows the message of a compiler that refuses its arguments, also
//! if the compiler ends before `zig build` has written to it.
//!
//! In the test `exit`, the client of the build server ends it while it is about to run `build.zig` again.
//!
//! The tests `max_rss` and `dll` are without `--watch`. In the test `max_rss`, a command needs more memory
//! than it may. In the test `dll`, an installed Windows program runs, and an older DLL is installed next to it.

const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    switch (builtin.os.tag) {
        .linux, .windows, .macos, .dragonfly, .freebsd, .netbsd, .openbsd => {},
        else => return, // `--watch` does not work there, or is not tested.
    }

    const main = addProgram(b, "main", b.path("main.zig"));
    const maker = addProgram(b, "maker", std.Build.LazyPath.zig_lib.path(b, "compiler/Maker.zig"));
    const compiler = addProgram(b, "compiler", b.path("compiler.zig"));
    for ([_][]const u8{ "watch", "server", "library", "old_linker", "run", "macho", "wit", "new_inputs", "configuration", "saves", "in_turn", "refused", "exit", "max_rss", "dll" }) |test_name| {
        if (std.mem.eql(u8, test_name, "old_linker") and builtin.os.tag != .linux) continue;
        // There, changes are lost while a build runs.
        const changes_during_build = for ([_][]const u8{ "new_inputs", "configuration", "saves", "in_turn" }) |name| {
            if (std.mem.eql(u8, test_name, name)) break true;
        } else false;
        if (changes_during_build and builtin.os.tag == .macos) continue;
        if (std.mem.eql(u8, test_name, "dll") and builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) continue;
        const run = b.addRunArtifact(main);
        run.addArtifactArg(maker);
        run.addArtifactArg(compiler);
        run.addFileArg(.zig_exe);
        run.addDirectoryArg(.zig_lib);
        run.addArg(test_name);
        run.setCwd(b.tmpPath());
        run.has_side_effects = true;
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }
}

fn addProgram(b: *std.Build, name: []const u8, root: std.Build.LazyPath) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{ .root_source_file = root, .target = b.graph.host }),
    });
}
