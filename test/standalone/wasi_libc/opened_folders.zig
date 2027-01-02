//! Uses files in folders that the program opened itself. Node.js checks the rights that the program has asked for, and
//! Wasmtime does not. The first folder is empty.
const std = @import("std");
const Io = std.Io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd: Io.Dir = .cwd();
    const outer = try cwd.createDirPathOpen(io, "outer", .{});
    defer outer.close(io);
    try outer.createDirPath(io, "inner");
    const inner = try outer.openDir(io, "inner", .{ .iterate = true });
    defer inner.close(io);
    for ([_]Io.Dir{ outer, inner }) |folder| {
        try testFiles(io, folder);
        try testAccess(io, folder);
    }
    try testIterate(io, inner);
    try inner.deleteTree(io, "folder");
    try inner.deleteFile(io, "file");
    try outer.deleteDir(io, "inner");

    // Without this option, the folder can only be opened.
    const no_access = try cwd.openDir(io, "outer", .{ .access_sub_paths = false });
    no_access.close(io);
    try expectError(error.FileNotFound, cwd.openDir(io, "missing", .{}));
    try expectError(error.NotDir, outer.openDir(io, "file", .{}));
    try Io.File.stdout().writeStreamingAll(io, "ok\n");
}

fn testFiles(io: Io, folder: Io.Dir) !void {
    var buffer: [20]u8 = undefined;
    try folder.writeFile(io, .{ .sub_path = "new", .data = "hello" });
    try expectEqualStrings("hello", try folder.readFile(io, "new", &buffer));
    {
        const file = try folder.openFile(io, "new", .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, "HE", 0);
        try file.writePositionalAll(io, " world", 5);
        try file.setLength(io, 10);
        try file.sync(io);
        try expectEqual(10, try file.length(io));
        try expectEqual(10, try file.readPositionalAll(io, &buffer, 0));
        try expectEqualStrings("HEllo worl", buffer[0..10]);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
        try expectEqual(1, (try file.stat(io)).mtime.toSeconds());
    }
    {
        const file = try folder.createFile(io, "new", .{ .read = true });
        defer file.close(io);
        try file.writeStreamingAll(io, "again");
        try expectEqual(5, try file.readPositionalAll(io, &buffer, 0));
    }
    try folder.rename("new", folder, "file", io);
    try expectError(error.FileNotFound, folder.openFile(io, "new", .{}));
    try expectEqualStrings("again", try folder.readFile(io, "file", &buffer));
}

fn testAccess(io: Io, folder: Io.Dir) !void {
    try folder.createDirPath(io, "folder");
    for ([_]Io.Dir.AccessOptions{ .{}, .{ .read = true }, .{ .write = true }, .{ .read = true, .write = true } }) |options| {
        for ([_][]const u8{ "file", "folder" }) |path| try folder.access(io, path, options);
        try expectError(error.FileNotFound, folder.access(io, "missing", options));
    }
}

fn testIterate(io: Io, folder: Io.Dir) !void {
    var count: usize = 0;
    var iterator = folder.iterate();
    while (try iterator.next(io)) |entry| : (count += 1) {
        try expect(std.mem.eql(u8, entry.name, if (entry.kind == .directory) "folder" else "file"));
    }
    try expectEqual(2, count);
}
