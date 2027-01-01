//! In place of the compiler. For `app`, it only writes the source files to `seen`, and then does what
//! `src/main.zig` says. It runs the real compiler for the build script. It is also the generator.
//! For `many files`, it writes more files than Windows can report at once. For `slow`, it takes some time.
//! It refuses a program with the name `refused` at once.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const source_paths = [_][]const u8{ "src/main.zig", "src/imported.zig", "src/generated", "src/other", "gen/a/b/folder/file" };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (std.mem.eql(u8, args[1], "generate")) return generate(io, arena);

    const is_app = for (args) |arg| {
        if (std.mem.eql(u8, arg, "refused")) std.process.fatal("no such option", .{});
        if (std.mem.eql(u8, arg, "app")) break true;
    } else false;
    if (!is_app) {
        const real_args = try arena.dupe([]const u8, args);
        real_args[0] = init.environ_map.get("REAL_COMPILER").?;
        var child = try std.process.spawn(io, .{ .argv = real_args });
        const term = try child.wait(io);
        std.process.exit(if (term == .exited) term.exited else 1);
    }

    if (std.mem.find(u8, try readSources(io, arena), "refuse") != null) std.process.fatal("refused", .{});

    var in_buffer: [64]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &in_buffer);
    var out = Io.File.stdout().writerStreaming(io, &.{});
    var server: std.zig.Server = .{ .in = &in.interface, .out = &out.interface };
    while (true) {
        const header = server.receiveMessage() catch |err| switch (err) {
            error.EndOfStream => return,
            else => |e| return e,
        };
        if (header.tag != .update) return;
        // `main.zig` looks at the brackets to find out if an update is running.
        const updates = try Io.Dir.cwd().readFileAlloc(io, "updates", arena, .unlimited);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = "updates", .data = try arena.print("{s}(", .{updates}) });
        const sources = try readSources(io, arena);
        if (std.mem.find(u8, sources, "slow") != null) try io.sleep(.fromSeconds(2), .awake);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = "updates", .data = try arena.print("{s}()", .{updates}) });
        if (std.mem.find(u8, sources, "crash") != null) {
            // On the BSDs, a core dump next to `build.zig` would count as a change of it.
            if (builtin.os.tag.isBSD()) try std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 });
            std.process.abort();
        }
        if (std.mem.find(u8, sources, "many files") != null) for (0..1000) |i| {
            const path = try arena.print("src/{s}{d}", .{ @as([100]u8, @splat('x')), i });
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "" });
        };
        var inputs: std.ArrayList(u8) = .empty;
        // The compiler also sends imports that do not exist.
        for (source_paths ++ .{ "src/main.zig/missing.zig", "src/missing/missing.zig" }, 0..) |path, i| {
            if (i != 0) try inputs.append(arena, 0);
            try inputs.append(arena, @backingInt(std.zig.Server.Message.PathPrefix.build_root) + 1);
            try inputs.appendSlice(arena, path);
        }
        try server.serveStringMessage(.file_system_inputs, inputs.items);
        try server.serveErrorBundle(.error_bundle, .empty);
    }
}

fn generate(io: Io, arena: std.mem.Allocator) !void {
    const cwd: Io.Dir = .cwd();
    const input = try cwd.readFileAlloc(io, "data/input/file", arena, .unlimited);
    const runs = try cwd.readFileAlloc(io, "runs", arena, .unlimited);
    try cwd.writeFile(io, .{ .sub_path = "runs", .data = try arena.print("{s}.", .{runs}) });
    try cwd.writeFile(io, .{ .sub_path = "src/generated", .data = input });
    try cwd.writeFile(io, .{ .sub_path = "seen", .data = input });
    if (std.mem.find(u8, input, "fail") != null) std.process.fatal("failed", .{});
    if (std.mem.find(u8, input, "replace folder") != null) {
        try cwd.createDirPath(io, "unwatched/input");
        try cwd.writeFile(io, .{ .sub_path = "unwatched/input/file", .data = input });
        try cwd.rename("data/input", cwd, try arena.print("unwatched/old_input{d}", .{runs.len}), io);
        try cwd.rename("unwatched/input", cwd, "data/input", io);
    }
    if (std.mem.find(u8, input, "delete folder") != null) {
        try cwd.deleteTree(io, "data/input");
        try cwd.createDirPath(io, "data/input");
        try cwd.writeFile(io, .{ .sub_path = "data/input/file", .data = input });
    }
}

fn readSources(io: Io, arena: std.mem.Allocator) ![]const u8 {
    const cwd: Io.Dir = .cwd();
    var contents: [source_paths.len][]const u8 = undefined;
    for (&contents, source_paths) |*content, path| {
        content.* = cwd.readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => try arena.print("no {s}", .{path}),
            else => |e| return e,
        };
    }
    const all = try std.mem.join(arena, "\n", &contents);
    try cwd.writeFile(io, .{ .sub_path = "seen", .data = all });
    return all;
}
