//! Runs `zig build` with `--watch` or as a build server in an empty directory, and changes the source
//! files. `compiler.zig` writes what it finds in them to `seen`, and in the tests `library` and `run`, the
//! program writes its result there. The test `refused` checks what `zig build` shows.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const build_zig =
    \\pub fn build(b: *@import("std").Build) void {
    \\    const app = b.addExecutable(.{
    \\        .name = "app",
    \\        .root_module = b.createModule(.{
    \\            .root_source_file = b.path("src/main.zig"),
    \\            .target = b.graph.host,
    \\        }),
    \\    });
    \\    b.default_step.dependOn(&app.step);
    \\
    \\    const generate = b.addSystemCommand(&.{ b.graph.zig_exe, "generate" });
    \\    generate.addFileInput(b.path("data/input/file"));
    \\    generate.addFileInput(b.path("data/other/file"));
    \\    generate.has_side_effects = true;
    \\    app.step.dependOn(&generate.step);
    \\
    \\    // They write the input of each other.
    \\    for ([_][2][]const u8{ .{ "data/one/file", "data/two/file" }, .{ "data/two/file", "data/one/file" } }) |paths| {
    \\        const rewrite = b.addSystemCommand(&.{ b.graph.zig_exe, "rewrite", paths[1] });
    \\        rewrite.addFileInput(b.path(paths[0]));
    \\        rewrite.has_side_effects = true;
    \\        b.default_step.dependOn(&rewrite.step);
    \\    }
    \\
    \\    const copy = b.addWriteFiles();
    \\    _ = copy.addCopyDirectory(b.path("only/copied"), "copied", .{});
    \\    const install = b.addInstallDirectory(.{ .source_dir = copy.getDirectory(), .install_dir = .prefix, .install_subdir = "" });
    \\    b.default_step.dependOn(&install.step);
    \\}
;

const new_inputs_build_zig =
    \\pub fn build(b: *@import("std").Build) void {
    \\    const app = b.addExecutable(.{
    \\        .name = "app",
    \\        .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = b.graph.host }),
    \\    });
    \\    const generate = b.addSystemCommand(&.{ b.graph.zig_exe, "generate" });
    \\    generate.addFileInput(b.path("data/input/file"));
    \\    generate.has_side_effects = true;
    \\    app.step.dependOn(&generate.step);
    \\
    \\    const copy = b.addWriteFiles();
    \\    _ = copy.addCopyDirectory(b.path("only"), "", .{});
    \\    const install = b.addInstallDirectory(.{ .source_dir = copy.getDirectory(), .install_dir = .prefix, .install_subdir = "" });
    \\
    \\    const gate = b.addSystemCommand(&.{ b.graph.zig_exe, "gate", "configuration 1" });
    \\    gate.has_side_effects = true;
    \\    gate.step.dependOn(&app.step);
    \\    gate.step.dependOn(&install.step);
    \\    b.default_step.dependOn(&gate.step);
    \\}
;

const saves_build_zig =
    \\pub fn build(b: *@import("std").Build) void {
    \\    const copy = b.addSystemCommand(&.{ b.graph.zig_exe, "copy" });
    \\    const output = copy.addOutputFileArg("output");
    \\    copy.addFileInput(b.path("src/saved"));
    \\    if (b.option([]const u8, "changes", "")) |changes| {
    \\        for ([_][]const u8{ "src/own", "src/own2" }) |path| copy.addFileInput(b.path(path));
    \\        copy.addArg(changes);
    \\    }
    \\    b.default_step.dependOn(&b.addInstallFile(output, "output").step);
    \\}
;

const library_build_zig =
    \\pub fn build(b: *@import("std").Build) void {
    \\    const app = b.addExecutable(.{ .name = "app", .root_module = module(b, "main") });
    \\    app.root_module.linkLibrary(b.addLibrary(.{ .name = "library", .root_module = module(b, "library") }));
    \\    app.root_module.addObject(b.addObject(.{ .name = "object", .root_module = module(b, "object") }));
    \\    const run = b.addRunArtifact(app);
    \\    run.has_side_effects = true;
    \\    b.default_step.dependOn(&run.step);
    \\}
    \\
    \\fn module(b: *@import("std").Build, name: []const u8) *@import("std").Build.Module {
    \\    return b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})), .target = b.graph.host });
    \\}
;

const old_linker_build_zig =
    \\pub fn build(b: *@import("std").Build) void {
    \\    const app = b.addExecutable(.{ .name = "app", .root_module = module(b, "main") });
    \\    const library = b.addLibrary(.{ .name = "library", .use_llvm = false, .use_lld = false, .root_module = module(b, "library") });
    \\    library.use_new_linker = false;
    \\    library.root_module.addCSourceFile(.{ .file = b.path("src/library.c") });
    \\    app.root_module.linkLibrary(library);
    \\    const object = b.addObject(.{ .name = "object", .use_llvm = false, .use_lld = false, .root_module = module(b, "object") });
    \\    object.use_new_linker = false;
    \\    object.root_module.addCSourceFile(.{ .file = b.path("src/object.c") });
    \\    app.root_module.addObject(object);
    \\    const run = b.addRunArtifact(app);
    \\    run.has_side_effects = true;
    \\    b.default_step.dependOn(&run.step);
    \\}
    \\
    \\fn module(b: *@import("std").Build, name: []const u8) *@import("std").Build.Module {
    \\    return b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})), .target = b.graph.host });
    \\}
;

const library_main_zig =
    \\extern fn library() u32;
    \\extern fn object() u32;
    \\pub fn main(init: @import("std").process.Init) !void {
    \\    const result = try init.arena.allocator().print("library {d}, object {d}", .{ library(), object() });
    \\    try @import("std").Io.Dir.cwd().writeFile(init.io, .{ .sub_path = "seen", .data = result });
    \\}
;

const run_build_zig =
    \\pub fn build(b: *@import("std").Build) void {
    \\    const app = b.addExecutable(.{
    \\        .name = "app",
    \\        .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = b.graph.host }),
    \\    });
    \\    // When this runs, the program of the build before is still installed.
    \\    const run = b.addRunArtifact(app);
    \\    const install = b.addInstallArtifact(app, .{});
    \\    install.step.dependOn(&run.step);
    \\    const run_installed = b.addRunArtifact(app);
    \\    run_installed.step.dependOn(&install.step);
    \\    b.default_step.dependOn(&run_installed.step);
    \\
    \\    // No step writes this file, so it has to be watched.
    \\    const tool = b.findProgramLazy(.{ .names = &.{"tool"} });
    \\    run.addFileArg(tool);
    \\    run_installed.addFileArg(tool);
    \\
    \\    const copy = b.addWriteFiles().addCopyFile(tool, "tool");
    \\    b.default_step.dependOn(&b.addInstallFile(tool, "installed_tool").step);
    \\    b.default_step.dependOn(&b.addInstallFile(copy, "copied_tool").step);
    \\
    \\    // A run step that uses the cache, because it has an output.
    \\    const run_cached = b.addRunArtifact(app);
    \\    run_cached.addFileArg(b.path("src/data"));
    \\    b.default_step.dependOn(&b.addInstallFile(run_cached.addOutputFileArg("data"), "data").step);
    \\
    \\    // This one must not be watched. It changes while it is built.
    \\    const options = b.addOptions();
    \\    options.addOptionPath("app", app.getEmittedBin());
    \\    run_installed.step.dependOn(&options.step);
    \\}
;

const run_main_zig =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    const arena = init.arena.allocator();
    \\    const args = try init.minimal.args.toSlice(arena);
    \\    const folder = if (std.mem.find(u8, args[0], "zig-out") == null) "cached" else "installed";
    \\    const cwd: std.Io.Dir = .cwd();
    \\    const tool = try cwd.readFileAlloc(init.io, args[1], arena, .unlimited);
    \\    if (args.len > 2) return cwd.writeFile(init.io, .{ .sub_path = args[2], .data = tool });
    \\    const line = try arena.print("{s} {d} {s}\n", .{ folder, @import("version.zig").version, tool });
    \\    const seen = try cwd.createFile(init.io, "seen", .{ .truncate = false });
    \\    defer seen.close(init.io);
    \\    try seen.writePositionalAll(init.io, line, try seen.length(init.io));
    \\}
;

const macho_build_zig =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
    \\        const target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .macos });
    \\        const app = b.addExecutable(.{ .name = "app", .use_llvm = false, .root_module = module(b, target, "main") });
    \\        const library = b.addLibrary(.{ .name = "library", .use_llvm = false, .root_module = module(b, target, "library") });
    \\        const object = b.addObject(.{ .name = "object", .use_llvm = false, .root_module = module(b, target, "object") });
    \\        const extra = b.addLibrary(.{ .name = "extra", .use_llvm = false, .root_module = module(b, target, "extra") });
    \\        app.root_module.linkLibrary(library);
    \\        app.root_module.addObject(object);
    \\        object.root_module.addObjectFile(extra.getEmittedBin());
    \\        for ([_]*std.Build.Step.Compile{ app, library, object }) |compile| install(b, arch, compile);
    \\        // The compiler does not support an incremental dynamic library for aarch64.
    \\        if (arch == .x86_64) install(b, arch, b.addLibrary(.{
    \\            .name = "dynamic",
    \\            .linkage = .dynamic,
    \\            .use_llvm = false,
    \\            .root_module = module(b, target, "dynamic"),
    \\        }));
    \\    }
    \\}
    \\
    \\fn module(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8) *std.Build.Module {
    \\    return b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})), .target = target });
    \\}
    \\
    \\fn install(b: *std.Build, arch: std.Target.Cpu.Arch, compile: *std.Build.Step.Compile) void {
    \\    const path = b.fmt("{t}-{s}", .{ arch, compile.name });
    \\    b.getInstallStep().dependOn(&b.addInstallFile(compile.getEmittedBin(), path).step);
    \\}
;

const wit_build_zig =
    \\pub fn build(b: *@import("std").Build) void {
    \\    for ([_]bool{ false, true }) |incremental| {
    \\        const app = b.addExecutable(.{
    \\            .name = if (incremental) "incremental" else "app",
    \\            .use_llvm = false,
    \\            .use_lld = false,
    \\            .root_module = b.createModule(.{
    \\                .root_source_file = b.path("src/main.zig"),
    \\                .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasip3 }),
    \\            }),
    \\        });
    \\        app.incremental = incremental;
    \\        app.entry = .disabled;
    \\        app.wasi_exec_model = .reactor;
    \\        app.wit_path = b.path("wit");
    \\        b.getInstallStep().dependOn(&b.addInstallFile(app.getEmittedBin(), app.name).step);
    \\    }
    \\}
;

const refused_count = 200;
const refused_build_zig = std.fmt.comptimePrint(
    \\pub fn build(b: *@import("std").Build) void {{
    \\    for (0..{d}) |_| {{
    \\        const app = b.addExecutable(.{{
    \\            .name = "refused",
    \\            .root_module = b.createModule(.{{
    \\                .root_source_file = b.path("src/main.zig"),
    \\                .target = b.graph.host,
    \\            }}),
    \\        }});
    \\        b.default_step.dependOn(&app.step);
    \\    }}
    \\}}
, .{refused_count});

const max_rss_build_zig =
    \\pub fn build(b: *@import("std").Build) void {
    \\    const run = b.addSystemCommand(&.{ b.graph.zig_exe, "version" });
    \\    run.has_side_effects = true;
    \\    run.step.max_rss = 65536;
    \\    b.default_step.dependOn(&run.step);
    \\
    \\    // With this, `zig build` itself needs more memory than the command may need.
    \\    if (b.option(bool, "large", "") orelse false) {
    \\        const data = b.allocator.alloc(u8, 200_000_000) catch @panic("OOM");
    \\        @memset(data, 'a');
    \\        b.step("write", "").dependOn(&b.addWriteFile("data", data).step);
    \\        run.step.max_rss = 100_000_000;
    \\    }
    \\}
;

const dll_build_zig =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    const library = addLibrary(b, "src/library.zig");
    \\    const app = b.addExecutable(.{ .name = "app", .root_module = module(b, "src/main.zig") });
    \\    app.root_module.linkLibrary(library);
    \\    const is_windows = @import("builtin").os.tag == .windows;
    \\    const install_library = b.addInstallArtifact(library, .{
    \\        .dest_sub_path = if (is_windows) "Tools/Library.dll" else "tools/library.dll",
    \\    });
    \\    b.getInstallStep().dependOn(&install_library.step);
    \\
    \\    // None of these depend on the installation of the library. Most depend on that of another library.
    \\    const other = addLibrary(b, "src/other.zig");
    \\    const folder = b.addWriteFiles();
    \\    _ = folder.addCopyFile(other.getEmittedBin(), "tools/library.dll");
    \\    const command = b.addSystemCommand(&.{
    \\        b.graph.zig_exe,
    \\        "build-lib",
    \\        "-dynamic",
    \\        "-fstrip",
    \\        "-target",
    \\        b.fmt("{t}-windows", .{@import("builtin").cpu.arch}),
    \\        "-femit-bin=zig-out/bin/tools/library.dll",
    \\        "-fno-emit-implib",
    \\        "src/other.zig",
    \\    });
    \\    for ([_]struct { []const u8, ?*std.Build.Step }{
    \\        .{ "run", null },
    \\        .{ "run-artifact", &b.addInstallArtifact(other, .{ .dest_sub_path = "tools/library.dll" }).step },
    \\        .{ "run-file", &b.addInstallFile(other.getEmittedBin(), "bin/tools/library.dll").step },
    \\        .{ "run-folder", &b.addInstallDirectory(.{
    \\            .source_dir = folder.getDirectory(),
    \\            .install_dir = .bin,
    \\            .install_subdir = "",
    \\        }).step },
    \\        .{ "run-folder-without-dll", &b.addInstallDirectory(.{
    \\            .source_dir = folder.getDirectory(),
    \\            .install_dir = .bin,
    \\            .install_subdir = "",
    \\            .exclude_extensions = &.{".dll"},
    \\        }).step },
    \\        .{ "run-command", &command.step },
    \\    }) |item| {
    \\        const name, const install_other = item;
    \\        const run = b.addRunArtifact(app);
    \\        run.has_side_effects = true;
    \\        run.expectExitCode(0);
    \\        run.skip_foreign_checks = true;
    \\        run.step.dependOn(&b.addInstallArtifact(app, .{ .dest_sub_path = "tools/app.exe" }).step);
    \\        if (install_other) |step| run.step.dependOn(step);
    \\        b.step(name, "").dependOn(&run.step);
    \\    }
    \\}
    \\
    \\fn addLibrary(b: *std.Build, path: []const u8) *std.Build.Step.Compile {
    \\    return b.addLibrary(.{ .name = "library", .linkage = .dynamic, .root_module = module(b, path) });
    \\}
    \\
    \\fn module(b: *std.Build, path: []const u8) *std.Build.Module {
    \\    return b.createModule(.{ .root_source_file = b.path(path), .target = b.resolveTargetQuery(.{ .os_tag = .windows }) });
    \\}
;

const dll_main_zig =
    \\extern fn library() [*:0]const u8;
    \\pub fn main(init: @import("std").process.Init) !void {
    \\    const data = @import("std").mem.span(library());
    \\    try @import("std").Io.Dir.cwd().writeFile(init.io, .{ .sub_path = "seen", .data = data });
    \\}
;

const Mode = enum { build, watch, server };

/// The build server that runs, if there is one.
var server: ?struct { stdin: Io.File, configuration_count: usize } = null;

/// In tenths of a second. Only a test that fails waits that long.
const max_wait = 1200;

const is_kqueue = switch (builtin.os.tag) {
    .dragonfly, .freebsd, .netbsd, .openbsd => true,
    else => false,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const maker, const compiler, const real_compiler, const zig_lib, const test_name = args[1..6].*;
    try Io.Dir.cwd().createDirPath(init.io, "unwatched");

    if (std.mem.eql(u8, test_name, "library")) return testLibrary(init, maker, real_compiler, zig_lib);
    if (std.mem.eql(u8, test_name, "old_linker")) return testOldLinker(init, maker, real_compiler, zig_lib);
    if (std.mem.eql(u8, test_name, "run")) {
        try testRun(init, maker, real_compiler, zig_lib, .watch);
        try testRun(init, maker, real_compiler, zig_lib, .server);
        return;
    }
    if (std.mem.eql(u8, test_name, "macho")) return testMachO(init, maker, real_compiler, zig_lib);
    if (std.mem.eql(u8, test_name, "wit")) return testWit(init, maker, real_compiler, zig_lib);
    if (std.mem.eql(u8, test_name, "max_rss")) return testMaxRss(init, maker, real_compiler, zig_lib);
    if (std.mem.eql(u8, test_name, "dll")) return DllTest.run(.{ .init = init, .maker = maker, .compiler = real_compiler, .zig_lib = zig_lib });
    try init.environ_map.put("REAL_COMPILER", real_compiler);
    if (std.mem.eql(u8, test_name, "exit")) return testExit(init, maker, compiler, zig_lib);
    if (std.mem.eql(u8, test_name, "configuration")) return testConfiguration(init, maker, compiler, zig_lib);
    if (std.mem.eql(u8, test_name, "saves")) return testSaves(init, maker, compiler, zig_lib);
    if (std.mem.eql(u8, test_name, "in_turn")) return testInTurn(init, maker, compiler, zig_lib);
    if (std.mem.eql(u8, test_name, "new_inputs")) {
        try testNewInputs(init, maker, compiler, zig_lib, .watch);
        try testNewInputs(init, maker, compiler, zig_lib, .server);
        return;
    }
    if (std.mem.eql(u8, test_name, "refused")) {
        try testRefused(init, maker, compiler, zig_lib, .build);
        try testRefused(init, maker, compiler, zig_lib, .watch);
        return;
    }
    try testCompiler(init, maker, compiler, zig_lib, if (std.mem.eql(u8, test_name, "server")) .server else .watch);
}

/// The compiler often ends before it gets its first request. There are many steps to make sure that it
/// happens. The message of the compiler must always be there.
fn testRefused(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8, mode: Mode) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, "src");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = refused_build_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/main.zig", .data = "" });

    var child = try start(init, maker, compiler, zig_lib, mode, &.{});
    defer child.kill(io);
    for (0..3000) |_| {
        try io.sleep(.fromMilliseconds(100), .awake);
        const log = try cwd.readFileAlloc(io, "log", arena, .unlimited);
        if (std.mem.find(u8, log, "Build Summary") == null) continue;
        const count = std.mem.count(u8, log, "no such option");
        if (count == refused_count) return;
        return fail(io, arena, try arena.print("{d} of {d} messages", .{ count, refused_count }));
    }
    return fail(io, arena, "the build did not end");
}

fn testLibrary(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, "src");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = library_build_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/main.zig", .data = library_main_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/library.zig", .data = "export fn library() u32 { return 1; }" });
    try cwd.writeFile(io, .{ .sub_path = "src/object.zig", .data = "export fn object() u32 { return 1; }" });

    var child = try start(init, maker, compiler, zig_lib, .watch, &.{});
    defer child.kill(io);
    if (!try wasSeen(io, arena, "library 1, object 1", 3000)) return fail(io, arena, "the first update failed");
    try changeUntil(io, arena, "src/library.zig", "export fn library() u32 { return 2; }", "library 2, object 1");
    try changeUntil(io, arena, "src/object.zig", "export fn object() u32 { return 2; }", "library 2, object 2");
    try changeUntil(io, arena, "src/library.zig", "export fn library() u32 { return 3; }", "library 3, object 2");
    try checkCompiler(io, arena);
}

/// The same with the old linker for ELF, and with C code in the library and the object.
fn testOldLinker(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, "src");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = old_linker_build_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/main.zig", .data = library_main_zig });
    for ([_][]const u8{ "library", "object" }) |name| {
        try cwd.writeFile(io, .{ .sub_path = try arena.print("src/{s}.zig", .{name}), .data = try zigAndC(arena, name, 1) });
        const c_path = try arena.print("src/{s}.c", .{name});
        try cwd.writeFile(io, .{ .sub_path = c_path, .data = try arena.print("int {s}_c(void) {{ return 10; }}", .{name}) });
    }

    var child = try start(init, maker, compiler, zig_lib, .watch, &.{});
    defer child.kill(io);
    if (!try wasSeen(io, arena, "library 11, object 11", 3000)) return fail(io, arena, "the first update failed");
    try changeUntil(io, arena, "src/library.zig", try zigAndC(arena, "library", 2), "library 12, object 11");
    try changeUntil(io, arena, "src/object.zig", try zigAndC(arena, "object", 2), "library 12, object 12");
    try changeUntil(io, arena, "src/library.c", "int library_c(void) { return 20; }", "library 22, object 12");
    try changeUntil(io, arena, "src/object.c", "int object_c(void) { return 20; }", "library 22, object 22");
    try changeUntil(io, arena, "src/object.zig", try zigAndC(arena, "object", 3), "library 22, object 23");
    try checkCompiler(io, arena);
}

fn zigAndC(arena: std.mem.Allocator, name: []const u8, number: usize) ![]const u8 {
    return arena.print(
        \\extern fn {0s}_c() c_int;
        \\var number: u32 = {1d};
        \\export fn {0s}() u32 {{
        \\    return @as(u32, @intCast({0s}_c())) + number;
        \\}}
    , .{ name, number });
}

/// Each build must run the new program twice: first the one in the cache, and then the one that it just
/// installed. Both print the version of the program and of the file that they get.
fn testRun(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8, mode: Mode) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, "src");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = run_build_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/main.zig", .data = run_main_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/version.zig", .data = "pub const version = 1;" });
    try cwd.writeFile(io, .{ .sub_path = "src/data", .data = "1" });
    try cwd.deleteTree(io, "prefix");
    try cwd.createDirPath(io, "prefix/bin");
    try cwd.writeFile(io, .{ .sub_path = "prefix/bin/tool", .data = "1", .flags = .{ .permissions = .executable_file } });
    try cwd.writeFile(io, .{ .sub_path = "seen", .data = "" });

    var child = try start(init, maker, compiler, zig_lib, mode, &.{ "--search-prefix", "prefix" });
    defer child.kill(io);
    if (!try wasSeen(io, arena, "installed 1 1", 3000)) return fail(io, arena, "the first update failed");
    var writes: usize = 1;
    for ([_][3][]const u8{
        .{ "src/version.zig", "pub const version = 2;", "installed 2 1" },
        .{ "src/version.zig", "pub const version = 3;", "installed 3 1" },
        .{ "prefix/bin/tool", "2", "installed 3 2" },
        .{ "src/version.zig", "pub const version = 4;", "installed 4 2" },
        .{ "prefix/bin/tool", "3", "installed 4 3" },
    }) |item| {
        const path, const data, const result = item;
        for (0..10) |_| {
            try writeFile(io, path, data);
            writes += 1;
            if (try wasSeen(io, arena, result, 100)) break;
        } else return fail(io, arena, try arena.print("no result after a change of {s} to: {s}", .{ path, data }));
        try io.sleep(.fromSeconds(1), .awake); // for a build that nobody asked for
        if (!std.mem.eql(u8, path, "prefix/bin/tool")) continue;
        for ([_][]const u8{ "zig-out/installed_tool", "zig-out/copied_tool" }) |tool| {
            if (!std.mem.eql(u8, try cwd.readFileAlloc(io, tool, arena, .unlimited), data))
                return fail(io, arena, try arena.print("{s} is not the new one", .{tool}));
        }
    }

    const seen = try cwd.readFileAlloc(io, "seen", arena, .unlimited);
    var lines = std.mem.splitScalar(u8, seen, '\n');
    var builds: usize = 0;
    while (lines.next()) |cached| : (builds += 1) {
        const installed = lines.next() orelse break; // another build started
        const cached_versions = std.mem.cutPrefix(u8, cached, "cached ") orelse "";
        const installed_versions = std.mem.cutPrefix(u8, installed, "installed ") orelse "";
        if (installed.len == 0) break;
        if (cached_versions.len == 0 or !std.mem.eql(u8, cached_versions, installed_versions))
            return fail(io, arena, try arena.print("a build did not run its own program twice:\n{s}", .{seen}));
    }
    // Other systems can report a change more than once.
    if (builtin.os.tag == .linux and builds > writes)
        return fail(io, arena, try arena.print("{d} builds after {d} changes:\n{s}", .{ builds, writes, seen }));
    try checkCompiler(io, arena);

    // While this file is missing, the step that uses it cannot run with the new program. It has to run when it is back.
    try cwd.deleteFile(io, "src/data");
    try changeUntil(io, arena, "src/version.zig", "pub const version = 5;", "installed 5 3");
    try io.sleep(.fromSeconds(2), .awake);
    try writeFile(io, "src/data", "2");
    for (0..300) |_| {
        try io.sleep(.fromMilliseconds(100), .awake);
        if (std.mem.eql(u8, try cwd.readFileAlloc(io, "zig-out/data", arena, .unlimited), "2")) return;
    }
    return fail(io, arena, "no result after an input was missing");
}

fn testMachO(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, "src");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = macho_build_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/extra.zig", .data = "export fn extra() void {}" });
    try writeMachOSources(io, arena, 1);
    var child = try start(init, maker, compiler, zig_lib, .watch, &.{});
    defer child.kill(io);
    if (!try wasInstalled(io, arena, 1, 3000)) return fail(io, arena, "the first update failed");
    for (2..6) |version| {
        for (0..10) |_| {
            try writeMachOSources(io, arena, version);
            if (try wasInstalled(io, arena, version, 300)) break;
        } else return fail(io, arena, try arena.print("no result of version {d}", .{version}));
    }
    try checkCompiler(io, arena);
}

/// The names of parameters are only in the WIT files and in the component.
fn testWit(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, "src");
    try cwd.createDirPath(io, "wit/deps");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = wit_build_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/main.zig", .data =
        \\export fn f(_: u32) void {}
        \\export fn @"a:file/i#f"(_: u32) void {}
        \\export fn @"a:folder/i#f"(_: u32) void {}
    });
    try cwd.writeFile(io, .{ .sub_path = "wit/world.wit", .data = "package a:b; world w { export f: func(world-1: u32); }" });
    try cwd.writeFile(io, .{ .sub_path = "wit/deps/file.wit", .data = "package a:file; interface i { f: func(file-1: u32); }" });

    var child = try start(init, maker, compiler, zig_lib, .watch, &.{});
    defer child.kill(io);
    if (!try areInComponents(io, "world-1", 3000)) return fail(io, arena, "the first update failed");
    try changeWit(io, arena, "wit/world.wit", "package a:b; world w { export a:file/i; }", "file-1");
    try changeWit(io, arena, "wit/deps/file.wit", "package a:file; interface i { f: func(file-2: u32); }", "file-2");

    // It needs a package that does not exist yet.
    try writeFile(io, "wit/world.wit", "package a:b; world w { export a:folder/i; }");
    try io.sleep(.fromSeconds(3), .awake);
    try cwd.createDirPath(io, "wit/deps/folder");
    try changeWit(io, arena, "wit/deps/folder/i.wit", "package a:folder; interface i { f: func(folder-1: u32); }", "folder-1");
    try changeWit(io, arena, "wit/deps/folder/i.wit", "package a:folder; interface i { f: func(folder-2: u32); }", "folder-2");
    try checkCompiler(io, arena);
}

fn changeWit(io: Io, arena: std.mem.Allocator, path: []const u8, data: []const u8, name: []const u8) !void {
    for (0..100) |_| {
        try writeFile(io, path, data);
        if (try areInComponents(io, name, 10)) return;
    }
    return fail(io, arena, try arena.print("no result after a change of {s} to: {s}", .{ path, data }));
}

fn areInComponents(io: Io, name: []const u8, tenths: usize) !bool {
    next: for (0..tenths) |_| {
        try io.sleep(.fromMilliseconds(100), .awake);
        for ([_][]const u8{ "zig-out/app", "zig-out/incremental" }) |path| {
            const data = Io.Dir.cwd().readFileAlloc(io, path, std.heap.page_allocator, .unlimited) catch |err| switch (err) {
                error.FileNotFound => continue :next,
                else => |e| return e,
            };
            defer std.heap.page_allocator.free(data);
            if (std.mem.find(u8, data, name) == null) continue :next;
        }
        return true;
    }
    return false;
}

/// A new compiler replaces one that ended, so the results are also right if it crashed.
fn checkCompiler(io: Io, arena: std.mem.Allocator) !void {
    const log = try Io.Dir.cwd().readFileAlloc(io, "log", arena, .unlimited);
    for ([_][]const u8{ "panic", "process terminated", "process exited" }) |text| {
        if (std.mem.find(u8, log, text) != null) return fail(io, arena, "the compiler crashed");
    }
}

/// The library and the object of each version use a function that only this version of the program has,
/// and also export something else than before. The object only needs `extra.zig` in versions 3 and 4.
/// In version 5, the program could not be linked if the object still had `extra`. The library is large
/// in version 4, so the linker has to move the code of the program.
fn writeMachOSources(io: Io, arena: std.mem.Allocator, version: usize) !void {
    for ([_][]const u8{ "library", "object", "dynamic" }) |name| {
        const has_helper = !std.mem.eql(u8, name, "dynamic");
        const has_extra = std.mem.eql(u8, name, "object") and (version == 3 or version == 4);
        const is_large = std.mem.eql(u8, name, "library") and version == 4;
        try writeFile(io, try arena.print("src/{s}.zig", .{name}), try arena.print(
            \\{2s}fn helper{1d}() {3s}
            \\export fn {0s}() [*:0]const u8 {{
            \\    helper{1d}();
            \\    return "{0s} version {1d}";
            \\}}
            \\export const {0s}{1d}: [{1d}000]u8 = @splat({1d});
            \\{4s}{5s}
        , .{
            name,
            version,
            if (has_helper) "extern " else "",
            if (has_helper) "void;" else "void {}",
            if (has_extra) "extern fn extra() void; export fn use_extra() void { extra(); }" else "",
            if (is_large) "export var large: [70 << 20]u8 = @splat(0);" else "",
        }));
    }
    try writeFile(io, "src/main.zig", try arena.print(
        \\extern fn library() [*:0]const u8;
        \\extern fn object() [*:0]const u8;
        \\export fn helper{d}() void {{}}
        \\pub fn main() u8 {{
        \\    return library()[0] ^ object()[0];
        \\}}
        \\{s}
    , .{ version, if (version == 5) "export fn extra() void {}" else "" }));
}

/// Whether all files in `zig-out` have the texts of this version. The library and the object also need
/// the name of the function that they call, and debug info.
fn wasInstalled(io: Io, arena: std.mem.Allocator, version: usize, tenths: usize) !bool {
    const library = try arena.print("library version {d}", .{version});
    const object = try arena.print("object version {d}", .{version});
    const dynamic = try arena.print("dynamic version {d}", .{version});
    const helper = try arena.print("_helper{d}\x00", .{version});
    next: for (0..tenths) |_| {
        try io.sleep(.fromMilliseconds(100), .awake);
        for ([_]struct { []const u8, []const []const u8 }{
            .{ "zig-out/x86_64-library", &.{ library, helper } },
            .{ "zig-out/x86_64-object", &.{ object, helper } },
            .{ "zig-out/x86_64-app", &.{ library, object } },
            .{ "zig-out/x86_64-dynamic", &.{dynamic} },
            .{ "zig-out/aarch64-library", &.{ library, helper } },
            .{ "zig-out/aarch64-object", &.{ object, helper } },
            .{ "zig-out/aarch64-app", &.{ library, object } },
        }) |expected| {
            const path, const texts = expected;
            const data = Io.Dir.cwd().readFileAlloc(io, path, std.heap.page_allocator, .unlimited) catch |err| switch (err) {
                error.FileNotFound => continue :next,
                else => |e| return e,
            };
            defer std.heap.page_allocator.free(data);
            for (texts) |text| if (std.mem.find(u8, data, text) == null) continue :next;
            if (!std.mem.endsWith(u8, path, "-app")) continue;
            if (segmentsOverlap(data)) {
                try fail(io, arena, try arena.print("the segments of {s} overlap", .{path}));
            }
            const arch: std.Target.Cpu.Arch = if (std.mem.find(u8, path, "x86_64") != null) .x86_64 else .aarch64;
            // `std.debug.MachOFile` does not support Windows.
            if (builtin.os.tag != .windows and !hasDebugInfo(io, path, arch)) continue :next;
        }
        return true;
    }
    return false;
}

/// Whether the debug info of the library and the object, which the linker leaves there, has their
/// functions at the right addresses.
fn hasDebugInfo(io: Io, path: []const u8, arch: std.Target.Cpu.Arch) bool {
    const gpa = std.heap.page_allocator;
    var app: std.debug.MachOFile = std.debug.MachOFile.load(gpa, io, path, arch) catch return false;
    defer app.deinit(gpa);
    for ([_][]const u8{ "_library", "_object" }) |name| {
        const address = for (app.symbols) |symbol| {
            if (std.mem.eql(u8, std.mem.sliceTo(app.strings[symbol.strx..], 0), name)) break symbol.addr;
        } else return false;
        const dwarf, const object_address = app.getDwarfForAddress(gpa, io, address) catch return false;
        const found = dwarf.getSymbolName(object_address) orelse return false;
        if (!std.mem.eql(u8, found, name[1..])) return false;
    }
    return true;
}

/// Also returns true if they are not in the order of their addresses, which macOS does not accept.
fn segmentsOverlap(file: []const u8) bool {
    const macho = std.macho;
    var header_reader: Io.Reader = .fixed(file);
    const header = header_reader.takeStruct(macho.mach_header_64, .little) catch unreachable;
    var command: usize = @sizeOf(macho.mach_header_64);
    var end: u64 = 0;
    for (0..header.ncmds) |_| {
        var reader: Io.Reader = .fixed(file[command..]);
        const segment = reader.takeStruct(macho.segment_command_64, .little) catch unreachable;
        command += segment.cmdsize;
        if (segment.cmd != .SEGMENT_64) continue;
        if (segment.vmaddr < end) return true;
        end = segment.vmaddr + segment.vmsize;
    }
    return false;
}

fn testCompiler(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8, mode: Mode) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd: Io.Dir = .cwd();

    try writeSources(io, "// 1 refuse");
    var child = try start(init, maker, compiler, zig_lib, mode, &.{});
    defer child.kill(io);

    // The compiler has not sent any files yet.
    if (!try wasSeen(io, arena, "1 refuse", 3000)) return fail(io, arena, "the first update did not start");
    // `imported.zig` is not a directory, so the second import cannot be watched.
    const import = "const imported = .{ @import(\"imported.zig\"), @import(\"imported.zig/file.zig\") }; ";
    try change(io, arena, "src/main.zig", import ++ "// 2 crash");
    try change(io, arena, "src/imported.zig", "// 3");
    try change(io, arena, "src/main.zig", import ++ "// 4");
    // A new compiler reads the files when it starts, and again for the update.
    try waitForLastUpdate(io, arena);
    // Now it has. Only the compiler knows that it uses `other`.
    try change(io, arena, "src/main.zig", import ++ "// 5 crash");
    try change(io, arena, "src/other", "// 6");
    try change(io, arena, "src/main.zig", import ++ "// 7 refuse");
    try change(io, arena, "src/other", "// 8");
    try change(io, arena, "src/main.zig", import ++ "// 9");

    // The generator writes a file that `app` used, and fails. That must not start an endless number of
    // updates. `change` may have started more than one.
    try change(io, arena, "data/input/file", "10 fail");
    try waitForLastUpdate(io, arena);
    try change(io, arena, "data/input/file", "11");
    // It uses `src` again, which is watched after this update.
    try waitForLastUpdate(io, arena);

    if (mode == .server) {
        try writeFile(io, "build.zig", build_zig ++ "\n// changed");
    } else {
        try change(io, arena, "src/main.zig", import ++ "// 12 many files");
    }
    try change(io, arena, "src/main.zig", import ++ "// 13");

    // On macOS, the changes could be lost while no `wait` is running.
    if (builtin.os.tag != .macos) {
        for (std.enums.values(Replacement)) |replacement| try testReplacement(io, arena, replacement, import);
        try testCopiedFolder(io, arena, mode);
        try testLinkedFile(io, arena, import);

        // The generator changes its own input, which must not start an endless number of updates. It is not in
        // the folder of `build.zig`, because the BSDs would count that as a change of `build.zig`.
        for ([_][]const u8{ "17 replace folder", "18 delete folder", "19 write file", "19 open file", "20 count" }) |text| {
            try change(io, arena, "data/input/file", text);
            try waitForLastUpdate(io, arena);
        }
        for (0..max_wait) |_| {
            const log = try cwd.readFileAlloc(io, "log", arena, .unlimited);
            if (std.mem.find(u8, log, "each build changes something in") != null) break;
            try pause(io, arena, .fromMilliseconds(100));
        } else return fail(io, arena, "no warning about the generator");
        try waitForLastUpdate(io, arena);
        // The next build runs it again, because it did not use the last contents. There is no other warning.
        const old_runs = try cwd.readFileAlloc(io, "runs", arena, .unlimited);
        try change(io, arena, "src/main.zig", import ++ "// 20");
        try waitForLastUpdate(io, arena);
        const runs = try cwd.readFileAlloc(io, "runs", arena, .unlimited);
        if (runs.len == old_runs.len) return fail(io, arena, "the generator did not run again");
        // Somebody else changes another input of it, during two builds in a row, while the compiler runs.
        try change(io, arena, "src/main.zig", import ++ "// 20 slow");
        for ([_][]const u8{ "first", "second" }) |text| {
            try pause(io, arena, .fromMilliseconds(500));
            const count = (try cwd.readFileAlloc(io, "runs", arena, .unlimited)).len;
            try writeFile(io, "data/other/file", text);
            for (0..max_wait) |_| {
                try pause(io, arena, .fromMilliseconds(100));
                if ((try cwd.readFileAlloc(io, "runs", arena, .unlimited)).len > count) break;
            } else return fail(io, arena, try arena.print("no build after the {s} change of the other input", .{text}));
        }
        try waitForLastUpdate(io, arena);
        const log = try cwd.readFileAlloc(io, "log", arena, .unlimited);
        if (std.mem.count(u8, log, "each build changes something in") != 1) return fail(io, arena, "more than one warning");
        try change(io, arena, "data/input/file", "21");
        // That must not hide a change by somebody else.
        try testReplacement(io, arena, .replace_during_update, import);

        if (mode == .watch) try testOtherProcess(init, maker, compiler, zig_lib);
    }

    if (builtin.os.tag == .windows and mode == .watch) {
        const log = try cwd.readFileAlloc(io, "log", arena, .unlimited);
        if (std.mem.find(u8, log, "overflowed") == null) return fail(io, arena, "the test wrote too few files");
    }
}

/// Changes files while a build runs that already used them, before anything watches them.
fn testNewInputs(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8, mode: Mode) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd: Io.Dir = .cwd();

    for ([_][]const u8{ ".zig-cache", "zig-out", "src", "only", "unwatched" }) |path| try cwd.deleteTree(io, path);
    try writeSources(io, "// 1");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = new_inputs_build_zig });
    try cwd.createDirPath(io, "unwatched/moved");
    try cwd.createDirPath(io, "unwatched/old/folder");
    for ([_][]const u8{ "unwatched/moved/file", "unwatched/old/file", "unwatched/old/folder/file", "unwatched/gates" }) |path| {
        try cwd.writeFile(io, .{ .sub_path = path, .data = if (std.mem.endsWith(u8, path, "gates")) "" else "// old" });
    }

    var gates: Gates = .{ .io = io, .arena = arena };
    try gates.close();
    var child = try start(init, maker, compiler, zig_lib, mode, &.{});
    defer child.kill(io);
    try gates.wait("configuration 1");
    try writeFile(io, "src/main.zig", "// 2");
    try gates.open();
    try waitUntilSeen(io, arena, "// 2");

    // The build after a change of `build.zig` is the first one again.
    try gates.close();
    for (2..4) |number| {
        const value = try arena.print("configuration {d}", .{number});
        try writeFile(io, "build.zig", try std.mem.replaceOwned(u8, arena, new_inputs_build_zig, "configuration 1", value));
        if (number == 3) try gates.open();
        try gates.wait(value);
    }

    // A new folder in one that is copied. Nothing may wait for the other end of the pipe.
    if (builtin.os.tag != .windows) {
        var mkfifo = try std.process.spawn(io, .{ .argv = &.{ "mkfifo", "unwatched/moved/pipe" } });
        _ = try mkfifo.wait(io);
        try cwd.access(io, "unwatched/moved/pipe", .{});
    }
    try gates.close();
    try cwd.rename("unwatched/moved", cwd, "only/moved", io);
    try gates.wait("configuration 3");
    try writeFile(io, "only/moved/file", "new");
    try gates.open();
    for (0..max_wait) |_| {
        try pause(io, arena, .fromMilliseconds(100));
        const copy = cwd.readFileAlloc(io, "zig-out/moved/file", arena, .unlimited) catch continue;
        if (std.mem.eql(u8, copy, "new")) break;
    } else return fail(io, arena, "the file in the new folder was not copied again");

    // A new folder that is imported. An old file or folder can also be moved there.
    for ([_][]const u8{ "write", "move_file", "move_folder" }, 3..) |how, number| {
        const folder = try arena.print("src/{s}", .{how});
        const file = try arena.print("{s}/file", .{folder});
        try gates.close();
        try cwd.createDirPath(io, folder);
        try cwd.writeFile(io, .{ .sub_path = file, .data = "// first" });
        try writeFile(io, "src/main.zig", try arena.print("// {d} +{s}", .{ number, file }));
        try gates.wait("configuration 3");
        if (std.mem.eql(u8, how, "write")) {
            try writeFile(io, file, "// old");
        } else if (std.mem.eql(u8, how, "move_file")) {
            try cwd.rename("unwatched/old/file", cwd, file, io);
        } else {
            try cwd.rename(folder, cwd, "unwatched/first", io);
            try cwd.rename("unwatched/old/folder", cwd, folder, io);
        }
        try gates.open();
        try waitUntilSeen(io, arena, "// old");
    }

    // `app` could not run in the last build, so nothing watched its files.
    try gates.waitForLast();
    try change(io, arena, "data/input/file", "fail");
    try waitForLastUpdate(io, arena);
    try gates.close();
    try change(io, arena, "data/input/file", "good");
    try gates.wait("configuration 3");
    try writeFile(io, "src/main.zig", "// 6");
    try gates.open();
    try waitUntilSeen(io, arena, "// 6");

    // The same, but the file changes right after the compiler used it, and that is right after another step wrote files.
    try gates.waitForLast();
    try change(io, arena, "data/input/file", "fail");
    try waitForLastUpdate(io, arena);
    try writeFile(io, "src/main.zig", "// save later");
    try change(io, arena, "data/input/file", "good");
    try waitUntilSeen(io, arena, "// later");

    // A file changes back while a build runs that read something else in between.
    try gates.close();
    try writeFile(io, "src/main.zig", "// 7");
    try gates.wait("configuration 3");
    try cwd.writeFile(io, .{ .sub_path = "unwatched/hold", .data = "" });
    try writeFile(io, "src/main.zig", "// 8");
    try gates.open();
    for (0..max_wait) |_| {
        try pause(io, arena, .fromMilliseconds(100));
        cwd.access(io, "unwatched/holding", .{}) catch continue;
        break;
    } else return fail(io, arena, "no build of // 8");
    try gates.close();
    try writeFile(io, "src/main.zig", "// 9");
    try cwd.deleteFile(io, "unwatched/holding");
    try gates.wait("configuration 3");
    try waitUntilSeen(io, arena, "// 9");
    try writeFile(io, "src/main.zig", "// 8");
    try gates.open();
    try waitUntilSeen(io, arena, "// 8");

    // Otherwise, there is only one build after a change.
    try gates.waitForLast();
    const old_count = try gates.count();
    try writeFile(io, "src/main.zig", "// 10");
    try waitUntilSeen(io, arena, "// 10");
    try gates.waitForLast();
    const builds = try gates.count() - old_count;
    if (builds != 1) return fail(io, arena, try arena.print("{d} builds after one change", .{builds}));
}

/// The last step of each build, which can wait until this process changed something.
const Gates = struct {
    io: Io,
    arena: std.mem.Allocator,
    old_count: usize = 0,

    fn read(gates: *const Gates) ![]const u8 {
        return Io.Dir.cwd().readFileAlloc(gates.io, "unwatched/gates", gates.arena, .unlimited);
    }

    /// Of builds that reached this step.
    fn count(gates: *const Gates) !usize {
        return std.mem.count(u8, try gates.read(), "configuration");
    }

    /// Call this while nothing is built.
    fn close(gates: *Gates) !void {
        try gates.waitForLast();
        gates.old_count = try gates.count();
        try Io.Dir.cwd().writeFile(gates.io, .{ .sub_path = "unwatched/closed", .data = "" });
    }

    fn open(gates: *const Gates) !void {
        return Io.Dir.cwd().deleteFile(gates.io, "unwatched/closed");
    }

    /// Waits for a build after `close`.
    fn wait(gates: *const Gates, value: []const u8) !void {
        for (0..3000) |_| {
            try pause(gates.io, gates.arena, .fromMilliseconds(100));
            if (try gates.count() > gates.old_count and std.mem.find(u8, try gates.read(), value) != null) return;
        }
        return fail(gates.io, gates.arena, try gates.arena.print("no build with {s}", .{value}));
    }

    fn waitForLast(gates: *const Gates) !void {
        var old: []const u8 = "?";
        for (0..600) |_| {
            const new = try gates.read();
            if (std.mem.eql(u8, old, new) and (new.len == 0 or new[new.len - 1] == '\n')) return;
            old = new;
            try pause(gates.io, gates.arena, .fromSeconds(2));
        }
        return fail(gates.io, gates.arena, "the builds did not end");
    }
};

/// An error in one of the files of the configuration must not end `--watch`, also not at the start.
fn testConfiguration(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd: Io.Dir = .cwd();

    try writeSources(io, "// 1");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    var child = try start(init, maker, compiler, zig_lib, .watch, &.{});
    defer child.kill(io);
    try waitForLog(io, arena, "has no member named 'build'", 1);
    try writeFile(io, "build.zig", build_zig);
    try waitUntilSeen(io, arena, "// 1");

    // Only the configuration needs this file, and it did not exist before.
    try writeFile(io, "build.zig.zon", ".{");
    try waitForLog(io, arena, "build.zig.zon:1:", 1);
    try writeFile(io, "src/main.zig", "// 2");
    try cwd.deleteFile(io, "build.zig.zon");
    try waitUntilSeen(io, arena, "// 2");

    // An editor that empties the file before it writes it.
    try writeFile(io, "build.zig", "");
    try waitForLog(io, arena, "has no member named 'build'", 2);
    try writeFile(io, "build.zig", "pub fn build(_: *@import(\"std\").Build) void { @import(\"missing.zig\"); }");
    try waitForLog(io, arena, "unable to load", 1);
    try writeFile(io, "src/main.zig", "// 3");
    try writeFile(io, "missing.zig", "");
    try writeFile(io, "build.zig", build_zig);
    try waitUntilSeen(io, arena, "// 3");
}

fn waitForLog(io: Io, arena: std.mem.Allocator, text: []const u8, count: usize) !void {
    for (0..3000) |_| {
        try io.sleep(.fromMilliseconds(100), .awake);
        const log = try Io.Dir.cwd().readFileAlloc(io, "log", arena, .unlimited);
        if (std.mem.count(u8, log, text) >= count) return;
    }
    return fail(io, arena, try arena.print("no message with: {s}", .{text}));
}

fn waitUntilSeen(io: Io, arena: std.mem.Allocator, data: []const u8) !void {
    if (!try wasSeen(io, arena, data, max_wait)) return fail(io, arena, try arena.print("no result of {s}", .{data}));
}

const Replacement = enum {
    delete,
    delete_parent,
    rename,
    replace,
    replace_during_update,
    replace_during_updates,
    create_during_update,
    replace_parent,
    link,
    replace_link,
    replace_link_target,
};

/// Only the compiler knows that it uses `folder/file`, and no other file in `gen` is used. Another folder
/// with this path must be noticed without any other change, and then it must be watched.
fn testReplacement(io: Io, arena: std.mem.Allocator, replacement: Replacement, import: []const u8) !void {
    const cwd: Io.Dir = .cwd();
    const folder = "gen/a/b/folder";
    const file = folder ++ "/file";
    const is_windows = builtin.os.tag == .windows;
    switch (replacement) {
        // Windows does not rename a folder if one in it is watched.
        .replace_parent => if (is_windows) return,
        // The BSDs do not watch the parents of a folder behind a link. Windows often does not allow links.
        .link, .replace_link, .replace_link_target => if (is_kqueue or is_windows) return,
        else => {},
    }

    const is_slow = switch (replacement) {
        .replace_during_update, .replace_during_updates, .create_during_update => true,
        else => false,
    };
    const slow = try arena.print("{s}// slow {t}", .{ import, replacement });
    const text = try arena.print("// 14 {t}", .{replacement});
    const old = try arena.print("unwatched/old_{t}", .{replacement});
    const new = try arena.print("unwatched/new_{t}/a", .{replacement});
    const new_folder = try arena.print("{s}/b/folder", .{new});
    try cwd.deleteTree(io, old);
    try cwd.createDirPath(io, new_folder);
    try cwd.writeFile(io, .{ .sub_path = try arena.print("{s}/file", .{new_folder}), .data = text });

    try waitForLastUpdate(io, arena);
    switch (replacement) {
        .delete, .delete_parent, .rename, .create_during_update => {
            const is_parent = replacement == .delete_parent;
            const path = if (is_parent) "gen/a" else folder;
            if (is_slow) {
                try change(io, arena, "src/main.zig", slow);
                try waitForLastUpdate(io, arena);
            }
            if (replacement == .rename) try cwd.rename(path, cwd, old, io) else try cwd.deleteTree(io, path);
            if (!try wasSeen(io, arena, "no " ++ file, max_wait))
                return fail(io, arena, try arena.print("no result of the first half of {t}", .{replacement}));
            if (!is_slow) try waitForLastUpdate(io, arena);
            try cwd.rename(if (is_parent) new else new_folder, cwd, path, io);
        },
        .replace, .replace_during_update, .replace_during_updates => {
            if (is_slow) try change(io, arena, "src/main.zig", slow);
            if (replacement == .replace_during_updates) for (0..5) |i| {
                const next = try arena.print("unwatched/next{d}", .{i});
                const next_text = try arena.print("// 13 {t} {d}", .{ replacement, i });
                try cwd.createDirPath(io, next);
                try cwd.writeFile(io, .{ .sub_path = try arena.print("{s}/file", .{next}), .data = next_text });
                try cwd.rename(folder, cwd, try arena.print("unwatched/old{d}", .{i}), io);
                try cwd.rename(next, cwd, folder, io);
                // The update that reads it is not done then.
                if (!try wasSeen(io, arena, next_text, max_wait)) return fail(io, arena, next_text);
            };
            try cwd.rename(folder, cwd, old, io);
            try cwd.rename(new_folder, cwd, folder, io);
        },
        .replace_parent => {
            try cwd.rename("gen/a", cwd, old, io);
            try cwd.rename(new, cwd, "gen/a", io);
        },
        .link, .replace_link => {
            if (replacement == .link) try cwd.rename(folder, cwd, old, io) else try cwd.deleteFile(io, folder);
            try cwd.symLink(io, try arena.print("../../../{s}", .{new_folder}), folder, .{});
        },
        .replace_link_target => {
            try cwd.rename("unwatched/new_replace_link/a", cwd, old, io);
            try cwd.rename(new, cwd, "unwatched/new_replace_link/a", io);
        },
    }
    if (!try wasSeen(io, arena, text, max_wait)) return fail(io, arena, try arena.print("no result of {t}", .{replacement}));
    try change(io, arena, file, try arena.print("// 15 {t}", .{replacement}));
    if (is_slow) try change(io, arena, "src/main.zig", try arena.print("{s}// 16 {t}", .{ import, replacement }));
}

/// `src/link` leads to another link, and that one to the file that changes. Their folder has no other source file.
fn testLinkedFile(io: Io, arena: std.mem.Allocator, import: []const u8) !void {
    if (is_kqueue) return; // It only reports new names in a folder that is watched.
    const cwd: Io.Dir = .cwd();
    const folder = ".." ++ Io.Dir.path.sep_str ++ "unwatched" ++ Io.Dir.path.sep_str ++ "linked" ++ Io.Dir.path.sep_str;
    try cwd.createDirPath(io, "unwatched/linked");
    try cwd.writeFile(io, .{ .sub_path = "unwatched/linked/file", .data = "// 16 file" });
    try cwd.writeFile(io, .{ .sub_path = "unwatched/linked/other", .data = "// 16 other" });
    cwd.symLink(io, folder ++ "link", "src/link", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return, // Windows often does not allow links.
        else => |e| return e,
    };
    try cwd.symLink(io, "file", "unwatched/linked/link", .{});
    try change(io, arena, "src/main.zig", try arena.print("{s}// 16 +src/link", .{import}));
    try waitUntilSeen(io, arena, "// 16 file");
    try change(io, arena, "unwatched/linked/file", "// 17 file");
    try waitForLastUpdate(io, arena);
    try cwd.deleteFile(io, "src/link");
    try cwd.symLink(io, folder ++ "other", "src/link", .{});
    try waitUntilSeen(io, arena, "// 16 other");
    try change(io, arena, "unwatched/linked/other", "// 17 other");
    try change(io, arena, "src/main.zig", try arena.print("{s}// 17", .{import}));
}

/// The step that copies this folder fails if it is deleted or cannot be opened. That must not end the watching,
/// and the step has to run again when the folder is back.
fn testCopiedFolder(io: Io, arena: std.mem.Allocator, mode: Mode) !void {
    const cwd: Io.Dir = .cwd();
    try waitForLastUpdate(io, arena);
    var failed_builds = try countFailedBuilds(io, arena, mode);
    try cwd.deleteTree(io, "only/copied");
    failed_builds = try waitForFailedBuild(io, arena, mode, failed_builds);
    if (builtin.os.tag != .windows) {
        // A link to itself.
        try cwd.symLink(io, "copied", "only/copied", .{});
        _ = try waitForFailedBuild(io, arena, mode, failed_builds);
        try cwd.deleteFile(io, "only/copied");
    }
    try cwd.createDirPath(io, "unwatched/copied");
    try cwd.writeFile(io, .{ .sub_path = "unwatched/copied/file", .data = "again" });
    try cwd.rename("unwatched/copied", cwd, "only/copied", io);
    for (0..max_wait) |_| {
        try pause(io, arena, .fromMilliseconds(100));
        const copy = cwd.readFileAlloc(io, "zig-out/copied/file", arena, .unlimited) catch continue;
        if (std.mem.eql(u8, copy, "again")) return;
    }
    return fail(io, arena, "the folder was not copied again");
}

fn waitForFailedBuild(io: Io, arena: std.mem.Allocator, mode: Mode, old_count: usize) !usize {
    for (0..max_wait) |_| {
        try io.sleep(.fromMilliseconds(100), .awake);
        const count = try countFailedBuilds(io, arena, mode);
        if (count > old_count) return count;
    }
    try fail(io, arena, "no build after a change of the copied folder");
    unreachable;
}

/// Somebody saves a file again and again, each time right after the last output. Each of these changes has to be built
/// at once, also if a step changes another input of its own each time.
fn testSaves(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd: Io.Dir = .cwd();

    try writeSavesSources(io);
    for ([_]bool{ false, true }) |changes_input| {
        try cwd.writeFile(io, .{ .sub_path = "src/saved", .data = "0" });
        var child = try start(init, maker, compiler, zig_lib, .watch, if (changes_input) &.{"-Dchanges=one"} else &.{});
        defer child.kill(io);
        // The step writes `seen` before it changes its input, so this also saves the file while the step still runs.
        const output_path = if (changes_input) "seen" else "zig-out/output";
        var late_count: usize = 0;
        for (0..31) |number| {
            const data = try arena.print("{d}", .{number});
            if (number > 0) try writeFile(io, "src/saved", data);
            const start_time: Io.Timestamp = .now(io, .awake);
            while (true) {
                try io.sleep(.fromMilliseconds(1), .awake);
                const duration = start_time.untilNow(io, .awake);
                const output = cwd.readFileAlloc(io, output_path, arena, .unlimited) catch "";
                if (std.mem.eql(u8, output, data)) {
                    // A build that waits for other changes takes at least 5 seconds.
                    if (number > 0 and duration.toSeconds() >= 4) late_count += 1;
                    break;
                }
                if (duration.toSeconds() >= max_wait / 10) return fail(io, arena, try arena.print("no build of {s}", .{data}));
            }
        }
        if (late_count > 2) return fail(io, arena, "builds that waited without a reason");
        const log = try cwd.readFileAlloc(io, "log", arena, .unlimited);
        if (std.mem.find(u8, log, "each build changes something in") != null)
            return fail(io, arena, "a warning without a reason");
    }
}

/// A step changes one of its inputs each time, but not the same one. That must not start an endless number of builds.
fn testInTurn(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd: Io.Dir = .cwd();

    try writeSavesSources(io);
    for ([_][]const u8{ "-Dchanges=in turn", "-Dchanges=replace in turn" }) |option| {
        try cwd.writeFile(io, .{ .sub_path = "runs", .data = "" });
        try cwd.writeFile(io, .{ .sub_path = "src/saved", .data = option });
        var child = try start(init, maker, compiler, zig_lib, .watch, &.{option});
        defer child.kill(io);
        try waitForLog(io, arena, "each build changes something in", 1);

        // This also starts only a few builds.
        const count = (try cwd.readFileAlloc(io, "runs", arena, .unlimited)).len;
        const data = try arena.print("{s} again", .{option});
        try writeFile(io, "src/saved", data);
        try waitUntilSeen(io, arena, data);
        try io.sleep(.fromSeconds(3), .awake);
        const new_count = (try cwd.readFileAlloc(io, "runs", arena, .unlimited)).len;
        if (new_count > count + 5) return fail(io, arena, try arena.print("{d} builds after one change", .{new_count - count}));
    }
}

fn writeSavesSources(io: Io) !void {
    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, "src");
    try cwd.createDirPath(io, "unwatched");
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = saves_build_zig });
    for ([_][]const u8{ "src/own", "src/own2" }) |path| try cwd.writeFile(io, .{ .sub_path = path, .data = "" });
}

/// Only counts builds that ended. The server does not show errors, but sends a message for each step.
fn countFailedBuilds(io: Io, arena: std.mem.Allocator, mode: Mode) !usize {
    const cwd: Io.Dir = .cwd();
    var count: usize = 0;
    if (mode != .server) {
        const log = try cwd.readFileAlloc(io, "log", arena, .unlimited);
        var builds = std.mem.splitSequence(u8, log, "Build Summary");
        while (builds.next()) |build| {
            if (builds.peek() != null and std.mem.find(u8, build, "failed opening source directory") != null) count += 1;
        }
        return count;
    }
    var messages: Io.Reader = .fixed(try cwd.readFileAlloc(io, "messages", arena, .unlimited));
    var has_failed = false;
    while (true) {
        const header = messages.takeStruct(std.zig.Server.Message.Header, .little) catch return count;
        var body: Io.Reader = .fixed(messages.take(header.bytes_len) catch return count);
        switch (header.tag) {
            .bsp_step_completed => {
                const step = try body.takeStruct(std.zig.Server.Message.BuildStepCompleted, .little);
                if (step.status == .failure) has_failed = true;
            },
            .bsp_build_completed => {
                if (has_failed) count += 1;
                has_failed = false;
            },
            else => {},
        }
    }
}

/// Another process that also runs `build.zig` must not replace `dependencies.zig` in the cache, because that
/// starts an update. Two with `--watch` would never end.
fn testOtherProcess(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const old = try findDependencies(io, arena);
    const common_args = try getCommonArgs(arena, maker, compiler, zig_lib);
    const result = try std.process.run(arena, io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ common_args, &.{"--list-steps"} }),
        .environ_map = init.environ_map,
    });
    if (!result.term.success()) return fail(io, arena, try arena.print("another process failed:\n{s}", .{result.stderr}));
    const new = try findDependencies(io, arena);
    if (new.inode != old.inode or new.mtime.nanoseconds != old.mtime.nanoseconds)
        return fail(io, arena, "another process replaced dependencies.zig");
}

fn findDependencies(io: Io, arena: std.mem.Allocator) !Io.File.Stat {
    const o = try Io.Dir.cwd().openDir(io, ".zig-cache/o", .{ .iterate = true });
    defer o.close(io);
    var it = o.iterate();
    while (try it.next(io)) |entry| {
        return o.statFile(io, try arena.print("{s}/dependencies.zig", .{entry.name}), .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => |e| return e,
        };
    }
    return error.TestFailed;
}

/// The server waits for more changes before it runs `build.zig` again. It must not lose the message of
/// the client in that time.
fn testExit(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    try writeSources(io, "// 1");
    var child = try start(init, maker, compiler, zig_lib, .server, &.{ "--debounce", "3000" });
    defer child.kill(io);
    if (try waitForMessage(io, arena, .bsp_build_completed, 1, 3000) == null) return fail(io, arena, "no build");
    try io.sleep(.fromSeconds(1), .awake);
    try writeFile(io, "build.zig", build_zig ++ "\n// changed");
    try io.sleep(.fromSeconds(1), .awake);

    var writer = child.stdin.?.writerStreaming(io, &.{});
    const client: std.zig.Client = .{ .in = undefined, .out = &writer.interface };
    try client.serveBodylessMessage(.exit);
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    if (!term.success()) return fail(io, arena, "the server lost the message to end");
}

fn testMaxRss(init: std.process.Init, maker: []const u8, compiler: []const u8, zig_lib: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const cwd: Io.Dir = .cwd();
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = max_rss_build_zig });
    try runBuild(init, maker, compiler, zig_lib, &.{ "--summary", "all" });
    const log = try cwd.readFileAlloc(io, "log", arena, .unlimited);
    if (std.mem.find(u8, log, "memory usage peaked at ") == null or std.mem.find(u8, log, " MaxRSS:") == null)
        return fail(io, arena, "the memory of the command is not checked or not shown");

    try runBuild(init, maker, compiler, zig_lib, &.{ "--summary", "all", "-Dlarge" });
    const large_log = try cwd.readFileAlloc(io, "log", arena, .unlimited);
    if (std.mem.find(u8, large_log, "memory usage peaked at ") != null)
        return fail(io, arena, "the memory of zig build was counted");
}

/// Only Windows runs the program. On other systems, this only checks which library is installed.
const DllTest = struct {
    init: std.process.Init,
    maker: []const u8,
    compiler: []const u8,
    zig_lib: []const u8,

    const installed_path = "zig-out/bin/tools/library.dll";

    fn run(t: DllTest) !void {
        const io = t.init.io;
        const arena = t.init.arena.allocator();

        const cwd: Io.Dir = .cwd();
        try cwd.createDirPath(io, "src");
        try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = dll_build_zig });
        try cwd.writeFile(io, .{ .sub_path = "src/main.zig", .data = dll_main_zig });
        // An installation does nothing if the old file has the same size and time.
        const other_source = try arena.print("{s} export const padding: [10_000]u8 = @splat(1);", .{try source(arena, "other")});
        try cwd.writeFile(io, .{ .sub_path = "src/other.zig", .data = other_source });

        // If the library is not installed, the program finds it in the cache.
        try t.build("run", "version 1", "version 1", .missing);
        try t.build("install", "version 2", "version 2", .unsigned);
        try t.build("run", "version 3", "version 3", .unsigned);

        for ([_][]const u8{ "run-artifact", "run-file", "run-command", "run-folder" }) |step| {
            // In the second build, the other library is already installed.
            for (0..2) |_| try t.build(step, "version 3", "other", .unsigned);
            const next_step = if (std.mem.eql(u8, step, "run-folder")) "run-folder-without-dll" else "run";
            try t.build(next_step, "version 3", "version 3", .unsigned);
        }

        const library = try cwd.readFileAlloc(io, installed_path, arena, .unlimited);
        const pe_offset = std.mem.readInt(u32, library[0x3c..][0..4], .little);
        library[pe_offset + 88] +%= 1; // the checksum
        const signed = try std.mem.concat(arena, u8, &.{ library, "signature" });
        try cwd.writeFile(io, .{ .sub_path = installed_path, .data = signed });
        try t.build("run", "version 3", "version 3", .signed);
        try t.build("run", "version 4", "version 4", .unsigned);
    }

    fn build(
        t: DllTest,
        step: []const u8,
        version: []const u8,
        expected: []const u8,
        installed: enum { missing, unsigned, signed },
    ) !void {
        const io = t.init.io;
        const arena = t.init.arena.allocator();
        const cwd: Io.Dir = .cwd();
        try cwd.writeFile(io, .{ .sub_path = "src/library.zig", .data = try source(arena, version) });
        try cwd.writeFile(io, .{ .sub_path = "seen", .data = "" });

        try runBuild(t.init, t.maker, t.compiler, t.zig_lib, &.{step});

        const library = cwd.readFileAlloc(io, installed_path, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => "",
            else => |e| return e,
        };
        const is_expected = switch (installed) {
            .missing => library.len == 0,
            .unsigned, .signed => std.mem.find(u8, library, expected) != null and
                std.mem.endsWith(u8, library, "signature") == (installed == .signed),
        };
        if (!is_expected)
            return fail(io, arena, try arena.print("wrong library after {s} of {s}", .{ step, version }));

        if (builtin.os.tag != .windows or std.mem.eql(u8, step, "install")) return;
        const seen = try cwd.readFileAlloc(io, "seen", arena, .unlimited);
        if (!std.mem.eql(u8, seen, expected))
            return fail(io, arena, try arena.print("the program got {s} after {s} of {s}", .{ seen, step, version }));
    }

    fn source(arena: std.mem.Allocator, result: []const u8) ![]const u8 {
        return arena.print("export fn library() [*:0]const u8 {{ return \"{s}\"; }}", .{result});
    }
};
/// Runs `zig build` once, and fails if it does.
fn runBuild(
    init: std.process.Init,
    maker: []const u8,
    compiler: []const u8,
    zig_lib: []const u8,
    options: []const []const u8,
) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    _ = init.environ_map.swapRemove("ZIG_PROGRESS");
    const log = try Io.Dir.cwd().createFile(io, "log", .{});
    defer log.close(io);
    var child = try std.process.spawn(io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ try getCommonArgs(arena, maker, compiler, zig_lib), options }),
        .environ_map = init.environ_map,
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
    });
    const term = try child.wait(io);
    if (!term.success()) return fail(io, arena, try arena.print("zig build {f}", .{term}));
}

fn writeSources(io: Io, main_zig: []const u8) !void {
    const cwd: Io.Dir = .cwd();
    var path_buffer: [20]u8 = undefined;
    try cwd.createDirPath(io, "src");
    try cwd.createDirPath(io, "gen/a/b/folder");
    try cwd.writeFile(io, .{ .sub_path = "gen/a/b/folder/file", .data = "" });
    try cwd.createDirPath(io, "only/copied");
    try cwd.writeFile(io, .{ .sub_path = "only/copied/file", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = build_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/imported.zig", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "src/other", .data = "" });
    try cwd.createDirPath(io, "data/input");
    try cwd.writeFile(io, .{ .sub_path = "data/input/file", .data = "" });
    for ([_][]const u8{ "data/one", "data/two", "data/other" }) |folder| {
        try cwd.createDirPath(io, folder);
        try cwd.writeFile(io, .{ .sub_path = try std.mem.print(&path_buffer, "{s}/file", .{folder}), .data = "" });
    }
    try cwd.writeFile(io, .{ .sub_path = "runs", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "rewrites", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "updates", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "src/main.zig", .data = main_zig });
}

fn start(
    init: std.process.Init,
    maker: []const u8,
    compiler: []const u8,
    zig_lib: []const u8,
    mode: Mode,
    options: []const []const u8,
) !std.process.Child {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd: Io.Dir = .cwd();

    // Steps that start less than 20 ms after a change of their input run twice, because they may have missed it.
    try io.sleep(.fromMilliseconds(100), .awake);

    _ = init.environ_map.swapRemove("ZIG_PROGRESS");
    const log = try cwd.createFile(io, "log", .{});
    defer log.close(io);
    const messages = try cwd.createFile(io, "messages", .{});
    defer messages.close(io);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, try getCommonArgs(arena, maker, compiler, zig_lib));
    switch (mode) {
        .build => {},
        .watch => try argv.append(arena, "--watch"),
        .server => try argv.append(arena, "--listen=-"),
    }
    try argv.append(arena, "-fincremental"); // The compiler stays alive for the next update.
    try argv.appendSlice(arena, options);
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = init.environ_map,
        .stdin = if (mode == .server) .pipe else .ignore,
        .stdout = .{ .file = if (mode == .server) messages else log },
        .stderr = .{ .file = log },
    });
    errdefer child.kill(io);
    server = if (mode == .server) .{ .stdin = child.stdin.?, .configuration_count = 1 } else null;
    if (mode == .server) try requestBuild(io, arena, child.stdin.?, 1);
    return child;
}

fn getCommonArgs(arena: std.mem.Allocator, maker: []const u8, compiler: []const u8, zig_lib: []const u8) ![]const []const u8 {
    return arena.dupe([]const u8, &.{
        maker,                                        "build",
        try arena.print("--zig-lib={s}", .{zig_lib}), try arena.print("--zig={s}", .{compiler}),
        "--global-cache=global-cache",                "--seed=0x0",
        "--summary",                                  "line",
        "--error-style",                              "verbose",
        "--cache-dir",                                ".zig-cache",
    });
}

/// Asks the build server for the default step of its nth configuration, and to watch its files.
fn requestBuild(io: Io, arena: std.mem.Allocator, stdin: Io.File, nth: usize) !void {
    const configuration_path = try waitForMessage(io, arena, .bsp_configuration, nth, 3000) orelse
        return fail(io, arena, "no configuration");
    const file = try Io.Dir.cwd().openFile(io, configuration_path, .{});
    defer file.close(io);
    const configuration = try std.Build.Configuration.loadFile(arena, io, file);

    var writer = stdin.writerStreaming(io, &.{});
    var client: std.zig.Client = .{ .in = undefined, .out = &writer.interface };
    try client.serveBuildSteps(&.{configuration.default_step}, .{ .watch = true });
}

/// Returns the body of the nth message with this tag.
fn waitForMessage(io: Io, arena: std.mem.Allocator, tag: std.zig.Server.Message.Tag, nth: usize, tenths: usize) !?[]const u8 {
    for (0..tenths) |_| {
        try io.sleep(.fromMilliseconds(100), .awake);
        if (try findMessage(io, arena, tag, nth)) |body| return body;
    }
    return null;
}

fn findMessage(io: Io, arena: std.mem.Allocator, tag: std.zig.Server.Message.Tag, nth: usize) !?[]const u8 {
    var reader: Io.Reader = .fixed(try Io.Dir.cwd().readFileAlloc(io, "messages", arena, .unlimited));
    var count: usize = 0;
    while (true) {
        const header = reader.takeStruct(std.zig.Server.Message.Header, .little) catch return null;
        const body = reader.take(header.bytes_len) catch return null;
        if (header.tag != tag) continue;
        count += 1;
        if (count == nth) return body;
    }
}

/// The build server needs a new request for each new configuration. On Windows, there can be more of them than
/// changes of `build.zig`, because a virus scanner also changes the metadata of new files.
fn pause(io: Io, arena: std.mem.Allocator, duration: Io.Duration) !void {
    try io.sleep(duration, .awake);
    const s = if (server) |*s| s else return;
    if (try findMessage(io, arena, .bsp_configuration, s.configuration_count + 1) == null) return;
    s.configuration_count += 1;
    try requestBuild(io, arena, s.stdin, s.configuration_count);
}

fn change(io: Io, arena: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    return changeUntil(io, arena, path, data, data);
}

fn changeUntil(io: Io, arena: std.mem.Allocator, path: []const u8, data: []const u8, result: []const u8) !void {
    // `zig build` only notices changes after the last update is done. So if nothing happens, try again.
    for (0..100) |_| {
        writeFile(io, path, data) catch |err| switch (err) {
            error.AccessDenied, error.FileNotFound => {}, // The generator replaces the folder just now.
            else => |e| return e,
        };
        if (try wasSeen(io, arena, result, 10)) return;
    }
    return fail(io, arena, try arena.print("no result after a change of {s} to: {s}", .{ path, data }));
}

fn writeFile(io: Io, path: []const u8, data: []const u8) !void {
    const cwd: Io.Dir = .cwd();
    // `kqueue` only reports new names in a folder, and not that a file changes. It would also report a
    // temporary file next to `path`.
    const new_path = if (is_kqueue) "unwatched/new" else path;
    try cwd.writeFile(io, .{ .sub_path = new_path, .data = data });
    if (is_kqueue) try cwd.rename(new_path, cwd, path, io);
}

/// Fails if there are updates again and again without a change.
fn waitForLastUpdate(io: Io, arena: std.mem.Allocator) !void {
    const cwd: Io.Dir = .cwd();
    var old: []const u8 = "";
    var changes: usize = 0;
    for (0..600) |_| {
        try pause(io, arena, .fromSeconds(2));
        const updates = try cwd.readFileAlloc(io, "updates", arena, .unlimited);
        const runs = try cwd.readFileAlloc(io, "runs", arena, .unlimited);
        const rewrites = try cwd.readFileAlloc(io, "rewrites", arena, .unlimited);
        const current = try arena.print("{s} {s} {s}", .{ runs, rewrites, updates });
        if (std.mem.eql(u8, current, old)) {
            if (!std.mem.endsWith(u8, updates, "(")) return;
        } else {
            changes += 1;
            if (changes == 40) return fail(io, arena, "updates without a change");
        }
        old = current;
    }
    return fail(io, arena, "an update did not end");
}

fn wasSeen(io: Io, arena: std.mem.Allocator, data: []const u8, tenths: usize) !bool {
    for (0..tenths) |_| {
        try pause(io, arena, .fromMilliseconds(100));
        const seen = Io.Dir.cwd().readFileAlloc(io, "seen", arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        if (std.mem.find(u8, seen, data) != null) return true;
    }
    return false;
}

fn fail(io: Io, arena: std.mem.Allocator, message: []const u8) !void {
    const log = try Io.Dir.cwd().readFileAlloc(io, "log", arena, .unlimited);
    std.debug.print("{s}\n\nThe output of zig build:\n{s}\n", .{ message, log });
    return error.TestFailed;
}
