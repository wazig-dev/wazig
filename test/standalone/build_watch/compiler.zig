//! In place of the compiler. For `app`, it only writes the source files to `seen`, and then does what
//! `src/main.zig` says. It runs the real compiler for the build script. It is also the generator.
//! For `many files`, it writes more files than Windows can report at once. For `slow`, it takes some time.
//! For `+path`, it also reads that file. For `save later`, it changes `src/main.zig` after it has read it, like somebody
//! who saves it then. With the argument `gate`, it waits while `main.zig` changes files. It also waits before it reads
//! the files if `unwatched/hold` exists. With the argument `rewrite`, it writes the same into a file again. With the
//! argument `copy`, it copies `src/saved`, and can also change other inputs of its own.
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
    if (std.mem.eql(u8, args[1], "gate")) return gate(io, arena, args[2]);
    if (std.mem.eql(u8, args[1], "rewrite")) return rewrite(io, arena, args[2]);
    if (std.mem.eql(u8, args[1], "copy")) return copy(io, arena, args[2], if (args.len > 3) args[3] else "");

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
        try hold(io);
        const sources = try readSources(io, arena);
        if (std.mem.find(u8, sources, "save later") != null)
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = source_paths[0], .data = "// later" });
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
        const missing_paths = [_][]const u8{ "src/main.zig/missing.zig", "src/missing/missing.zig" };
        for (try std.mem.concat(arena, []const u8, &.{ try getSourcePaths(io, arena), &missing_paths }), 0..) |path, i| {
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
    if (std.mem.find(u8, input, "write file") != null) {
        try cwd.writeFile(io, .{ .sub_path = "unwatched/new", .data = input });
        try cwd.rename("unwatched/new", cwd, "data/input/file", io);
    }
    if (std.mem.find(u8, input, "count") != null) {
        try cwd.writeFile(io, .{ .sub_path = "unwatched/new", .data = try arena.print("{s}.", .{input}) });
        try cwd.rename("unwatched/new", cwd, "data/input/file", io);
    }
    // A program can do this if there is nothing to write.
    if (std.mem.find(u8, input, "open file") != null) {
        const file = try cwd.openFile(io, "data/input/file", .{ .mode = .read_write });
        file.close(io);
    }
}

fn rewrite(io: Io, arena: std.mem.Allocator, path: []const u8) !void {
    const cwd: Io.Dir = .cwd();
    try cwd.writeFile(io, .{ .sub_path = path, .data = try cwd.readFileAlloc(io, path, arena, .unlimited) });
    const rewrites = try cwd.createFile(io, "rewrites", .{ .truncate = false });
    defer rewrites.close(io);
    try rewrites.writePositionalAll(io, ".", try rewrites.length(io));
}

fn copy(io: Io, arena: std.mem.Allocator, output_path: []const u8, changes: []const u8) !void {
    const cwd: Io.Dir = .cwd();
    const data = try cwd.readFileAlloc(io, "src/saved", arena, .unlimited);
    try cwd.writeFile(io, .{ .sub_path = output_path, .data = data });
    if (changes.len == 0) return;
    try cwd.writeFile(io, .{ .sub_path = "seen", .data = data });
    const own = try cwd.readFileAlloc(io, "src/own", arena, .unlimited);
    if (std.mem.eql(u8, changes, "one")) return cwd.writeFile(io, .{ .sub_path = "src/own", .data = try arena.print("{s}.", .{own}) });
    const runs = try cwd.readFileAlloc(io, "runs", arena, .unlimited);
    try cwd.writeFile(io, .{ .sub_path = "runs", .data = try arena.print("{s}.", .{runs}) });
    const path = if (runs.len % 2 == 0) "src/own" else "src/own2";
    if (std.mem.eql(u8, changes, "replace in turn")) try cwd.deleteFile(io, path);
    try cwd.writeFile(io, .{ .sub_path = path, .data = runs });
}

/// Runs at the end of a build. `main.zig` waits for the new line in `gates`, then it changes files, and then it
/// deletes `closed`.
fn gate(io: Io, arena: std.mem.Allocator, value: []const u8) !void {
    const cwd: Io.Dir = .cwd();
    const gates = try cwd.readFileAlloc(io, "unwatched/gates", arena, .unlimited);
    const line = try arena.print("{s}{s}", .{ gates, value });
    try cwd.writeFile(io, .{ .sub_path = "unwatched/gates", .data = line });
    for (0..3000) |_| {
        cwd.access(io, "unwatched/closed", .{}) catch break;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    try cwd.writeFile(io, .{ .sub_path = "unwatched/gates", .data = try arena.print("{s}\n", .{line}) });
}

fn hold(io: Io) !void {
    const cwd: Io.Dir = .cwd();
    cwd.access(io, "unwatched/hold", .{}) catch return;
    try cwd.rename("unwatched/hold", cwd, "unwatched/holding", io);
    for (0..3000) |_| {
        cwd.access(io, "unwatched/holding", .{}) catch return;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
}

fn getSourcePaths(io: Io, arena: std.mem.Allocator) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.appendSlice(arena, &source_paths);
    const main_zig = Io.Dir.cwd().readFileAlloc(io, source_paths[0], arena, .unlimited) catch "";
    var words = std.mem.tokenizeScalar(u8, main_zig, ' ');
    while (words.next()) |word| if (word[0] == '+') try paths.append(arena, word[1..]);
    return paths.items;
}

fn readSources(io: Io, arena: std.mem.Allocator) ![]const u8 {
    const cwd: Io.Dir = .cwd();
    const paths = try getSourcePaths(io, arena);
    const contents = try arena.alloc([]const u8, paths.len);
    for (contents, paths) |*content, path| {
        content.* = cwd.readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => try arena.print("no {s}", .{path}),
            else => |e| return e,
        };
    }
    const all = try std.mem.join(arena, "\n", contents);
    try cwd.writeFile(io, .{ .sub_path = "seen", .data = all });
    return all;
}
