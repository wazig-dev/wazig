//! Changes a file some time after a build started, and looks at the results of the next ones. They are
//! right at any time of the change, so this does not depend on timing. Without the checks in
//! `std.Build.Cache.Manifest`, some of them are wrong.

const std = @import("std");
const Io = std.Io;

const pauses = [_]u64{ 20, 50, 100, 200, 300, 500 };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const compiler: Compiler = .{ .init = init, .exe = args[1], .lib = args[2] };
    if (std.mem.eql(u8, args[3], "zig")) try testZig(compiler) else try testC(compiler);
}

/// The compiler takes `version.zig` from its cache, and has to wait for `large.zig`.
fn testZig(compiler: Compiler) !void {
    const arena = compiler.init.arena.allocator();
    try compiler.writeFile("main.zig",
        \\const std = @import("std");
        \\pub fn main() void {
        \\    _ = @import("large.zig");
        \\    std.debug.print("version {d}", .{@import("version.zig").version});
        \\}
    );
    var large: Io.Writer.Allocating = .init(arena);
    for (0..100_000) |i| try large.writer.print("fn function{d}(x: u32) u32 {{ return x *% {d} +% 1; }}\n", .{ i, i });

    const argv = [_][]const u8{ "run", "main.zig" };
    try compiler.writeFile("large.zig", large.written());
    try compiler.writeFile("version.zig", "pub const version = 0;");
    try compiler.expectOutput(&argv, 0);
    for (pauses, 1..) |pause, version| {
        try large.writer.print("// {d}\n", .{version});
        try compiler.writeFile("large.zig", large.written());
        try compiler.buildAndChange(&argv, pause, "version.zig", try arena.print("pub const version = {d};", .{version}));
        // The second one may be from the cache.
        for (0..2) |_| try compiler.expectOutput(&argv, version);
    }

    // Like two changes on a file system that only counts seconds. The first build has to be done in this
    // second, so it is tried again if that takes too long.
    const io = compiler.init.io;
    try compiler.writeFile("large.zig", "");
    try compiler.expectOutput(&argv, pauses.len);
    for (0..5) |i| {
        const timestamp = Io.Timestamp.now(io, .real).addDuration(.fromMilliseconds(1900));
        try compiler.writeVersion(100 + i, timestamp);
        try compiler.expectOutput(&argv, 100 + i);
        if (Io.Timestamp.now(io, .real).nanoseconds >= timestamp.nanoseconds) continue;
        try compiler.writeVersion(200 + i, timestamp);
        for (0..2) |_| try compiler.expectOutput(&argv, 200 + i);
        break;
    }
}

/// Clang reads `version.h` at once, and then needs some time.
fn testC(compiler: Compiler) !void {
    const arena = compiler.init.arena.allocator();
    var large: Io.Writer.Allocating = .init(arena);
    try large.writer.writeAll("#include \"version.h\"\nconst char version[] = VERSION;\n");
    for (0..1500) |i| try large.writer.print(
        "int function{d}(int x) {{ for (int i = 0; i < x; i++) x += i * {d} ^ (x >> 3); return x; }}\n",
        .{ i, i },
    );

    try compiler.writeFile("large.c", large.written());
    try compiler.writeFile("version.h", "#define VERSION \"version 0\"");
    const argv = [_][]const u8{ "build-obj", "-Ofast", "large.c", "-femit-bin=large.o", "--verbose-cc" };
    const first = try compiler.run(&argv);
    // A compiler without LLVM cannot do this.
    if (std.mem.find(u8, first.stderr, "aro does not support compiling C objects") != null) return;
    for (pauses, 1..) |pause, version| {
        try large.writer.print("// {d}\n", .{version});
        try compiler.writeFile("large.c", large.written());
        const header = try arena.print("#define VERSION \"version {d}\"", .{version});
        try compiler.buildAndChange(&argv, pause, "version.h", header);
        for (0..2) |_| try compiler.expectObject(&argv, "large.o", version);
    }

    // A file that was just written does not prevent the use of the cache.
    try compiler.writeFile("small.c", "#include \"version.h\"\nconst char version[] = VERSION;\n");
    const small_argv = [_][]const u8{ "build-obj", "small.c", "-femit-bin=small.o", "--verbose-cc" };
    for (100..110) |version| {
        try compiler.writeFile("version.h", try arena.print("#define VERSION \"version {d}\"", .{version}));
        try compiler.expectObject(&small_argv, "small.o", version);
        const result = try compiler.run(&small_argv);
        if (std.mem.find(u8, result.stderr, "small.c") == null) continue;
        std.debug.print("the C file was compiled again:\n{s}\n", .{result.stderr});
        return error.TestFailed;
    }
}

const Compiler = struct {
    init: std.process.Init,
    exe: []const u8,
    lib: []const u8,

    fn getArgv(compiler: Compiler, args: []const []const u8) ![]const []const u8 {
        return std.mem.concat(compiler.init.arena.allocator(), []const u8, &.{
            &.{compiler.exe}, args, &.{ "--zig-lib-dir", compiler.lib, "--cache-dir", "cache", "--global-cache-dir", "global-cache" },
        });
    }

    fn run(compiler: Compiler, args: []const []const u8) !std.process.RunResult {
        return std.process.run(compiler.init.arena.allocator(), compiler.init.io, .{
            .argv = try compiler.getArgv(args),
            .environ_map = compiler.init.environ_map,
        });
    }

    fn buildAndChange(compiler: Compiler, args: []const []const u8, pause: u64, path: []const u8, data: []const u8) !void {
        const io = compiler.init.io;
        var child = try std.process.spawn(io, .{
            .argv = try compiler.getArgv(args),
            .environ_map = compiler.init.environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(io);
        try io.sleep(.fromMilliseconds(@intCast(pause)), .awake);
        try compiler.writeFile(path, data);
        _ = try child.wait(io);
    }

    /// Replaces the file, so that the compiler never finds only a part of it.
    fn writeFile(compiler: Compiler, path: []const u8, data: []const u8) !void {
        const io = compiler.init.io;
        const cwd: Io.Dir = .cwd();
        try cwd.writeFile(io, .{ .sub_path = "new", .data = data });
        try cwd.rename("new", cwd, path, io);
    }

    /// Keeps the metadata if the file is written again with the same timestamp.
    fn writeVersion(compiler: Compiler, version: usize, timestamp: Io.Timestamp) !void {
        const io = compiler.init.io;
        const data = try compiler.init.arena.allocator().print("pub const version = {d};", .{version});
        const file = try Io.Dir.cwd().createFile(io, "version.zig", .{ .truncate = false });
        defer file.close(io);
        try file.writePositionalAll(io, data, 0);
        try file.setLength(io, data.len);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = timestamp } });
    }

    fn expectOutput(compiler: Compiler, args: []const []const u8, version: usize) !void {
        const result = try compiler.run(args);
        try compiler.expectVersion(result.stderr, result.stderr, version);
    }

    fn expectObject(compiler: Compiler, args: []const []const u8, path: []const u8, version: usize) !void {
        const arena = compiler.init.arena.allocator();
        const result = try compiler.run(args);
        const object = try Io.Dir.cwd().readFileAlloc(compiler.init.io, path, arena, .unlimited);
        const start = std.mem.find(u8, object, "version ") orelse object.len;
        try compiler.expectVersion(std.mem.sliceTo(object[start..], 0), result.stderr, version);
    }

    fn expectVersion(compiler: Compiler, found: []const u8, stderr: []const u8, version: usize) !void {
        const expected = try compiler.init.arena.allocator().print("version {d}", .{version});
        if (std.mem.eql(u8, found, expected)) return;
        std.debug.print("expected '{s}', found '{s}'. The compiler printed:\n{s}\n", .{ expected, found, stderr });
        return error.TestFailed;
    }
};
