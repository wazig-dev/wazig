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
    \\    generate.addFileInput(b.path("input/file"));
    \\    generate.has_side_effects = true;
    \\    app.step.dependOn(&generate.step);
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

const Mode = enum { build, watch, server };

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
    try init.environ_map.put("REAL_COMPILER", real_compiler);
    if (std.mem.eql(u8, test_name, "exit")) return testExit(init, maker, compiler, zig_lib);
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
    // Now it has. Only the compiler knows that it uses `other`.
    try change(io, arena, "src/main.zig", import ++ "// 5 crash");
    try change(io, arena, "src/other", "// 6");
    try change(io, arena, "src/main.zig", import ++ "// 7 refuse");
    try change(io, arena, "src/other", "// 8");
    try change(io, arena, "src/main.zig", import ++ "// 9");

    // The generator writes a file that `app` used, and fails. That must not start an endless number of
    // updates. `change` may have started more than one.
    try change(io, arena, "input/file", "10 fail");
    try waitForLastUpdate(io, arena);
    try change(io, arena, "input/file", "11");

    if (mode == .server) {
        // A new configuration needs a new request.
        try writeFile(io, "build.zig", build_zig ++ "\n// changed");
        try requestBuild(io, arena, child.stdin.?, 2);
    } else {
        try change(io, arena, "src/main.zig", import ++ "// 12 many files");
    }
    try change(io, arena, "src/main.zig", import ++ "// 13");

    // A deleted folder is noticed, and another folder with the same path is watched again. On macOS, the
    // deletion could be lost while no `wait` is running.
    const Action = enum { none, delete, delete_again, replace, replace_parent };
    if (builtin.os.tag != .macos) for (std.enums.values(Action), 0..) |action, i| {
        switch (action) {
            .none => {},
            .delete, .delete_again => {
                try cwd.deleteTree(io, "src/parent/folder");
                if (!try wasSeen(io, arena, "no src/parent/folder/file", 300)) return fail(io, arena, "no result after deleting a folder");
                if (action == .delete) try waitForLastUpdate(io, arena);
                try cwd.createDirPath(io, "src/parent/folder");
                if (is_kqueue) {
                    try writeFile(io, "src/parent/folder/file", "// created");
                    if (!try wasSeen(io, arena, "// created", 300)) return fail(io, arena, "no result after creating a folder");
                }
            },
            // On Windows, the parent of a watched folder cannot be renamed, and renaming the folder
            // itself is not noticed.
            .replace, .replace_parent => if (builtin.os.tag == .windows) continue else for (0..20) |n| {
                const path = if (action == .replace) "src/parent/folder" else "src/parent";
                try cwd.rename(path, cwd, try arena.print("unwatched/{t}{d}", .{ action, n }), io);
                try cwd.createDirPath(io, "src/parent/folder");
            },
        }
        try writeFile(io, "src/parent/folder/file", "");
        try change(io, arena, "src/main.zig", try arena.print("{s}// 14.{d}", .{ import, i }));
        // An update that was already running can find the first change, but not the second.
        try change(io, arena, "src/parent/folder/file", try arena.print("// 15.{d}", .{i}));
        try change(io, arena, "src/parent/folder/file", try arena.print("// 16.{d}", .{i}));
    };

    if (builtin.os.tag == .windows and mode == .watch) {
        const log = try cwd.readFileAlloc(io, "log", arena, .unlimited);
        if (std.mem.find(u8, log, "overflowed") == null) return fail(io, arena, "the test wrote too few files");
    }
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

fn writeSources(io: Io, main_zig: []const u8) !void {
    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, "src/parent/folder");
    try cwd.writeFile(io, .{ .sub_path = "src/parent/folder/file", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "build.zig", .data = build_zig });
    try cwd.writeFile(io, .{ .sub_path = "src/imported.zig", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "src/other", .data = "" });
    try cwd.createDirPath(io, "input");
    try cwd.writeFile(io, .{ .sub_path = "input/file", .data = "" });
    try cwd.writeFile(io, .{ .sub_path = "runs", .data = "" });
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

    _ = init.environ_map.swapRemove("ZIG_PROGRESS");
    const log = try cwd.createFile(io, "log", .{});
    defer log.close(io);
    const messages = try cwd.createFile(io, "messages", .{});
    defer messages.close(io);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        maker,                                        "build",
        try arena.print("--zig-lib={s}", .{zig_lib}), try arena.print("--zig={s}", .{compiler}),
        "--global-cache=global-cache",                "--seed=0x0",
        "--summary",                                  "line",
        "--error-style",                              "verbose",
    });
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
    if (mode == .server) try requestBuild(io, arena, child.stdin.?, 1);
    return child;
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
        var reader: Io.Reader = .fixed(try Io.Dir.cwd().readFileAlloc(io, "messages", arena, .unlimited));
        var count: usize = 0;
        while (true) {
            const header = reader.takeStruct(std.zig.Server.Message.Header, .little) catch break;
            const body = reader.take(header.bytes_len) catch break;
            if (header.tag != tag) continue;
            count += 1;
            if (count == nth) return body;
        }
    }
    return null;
}

fn change(io: Io, arena: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    return changeUntil(io, arena, path, data, data);
}

fn changeUntil(io: Io, arena: std.mem.Allocator, path: []const u8, data: []const u8, result: []const u8) !void {
    // `zig build` only notices changes after the last update is done. So if nothing happens, try again.
    for (0..100) |_| {
        try writeFile(io, path, data);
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
    var runs: []const u8 = "";
    for (0..15) |_| {
        try io.sleep(.fromSeconds(2), .awake);
        const old_runs = runs;
        runs = try Io.Dir.cwd().readFileAlloc(io, "runs", arena, .unlimited);
        if (std.mem.eql(u8, runs, old_runs)) return;
    }
    return fail(io, arena, "updates without a change");
}

fn wasSeen(io: Io, arena: std.mem.Allocator, data: []const u8, tenths: usize) !bool {
    for (0..tenths) |_| {
        try io.sleep(.fromMilliseconds(100), .awake);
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
