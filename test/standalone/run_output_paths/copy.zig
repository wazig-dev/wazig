//! Writes to all kinds of outputs: the contents of a file, or of stdin for `-`, or the name of the program for
//! `name`, or whether there is a `PATH` for `environment`.

const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd: Io.Dir = .cwd();
    const args = try init.minimal.args.toSlice(arena);
    const contents = if (std.mem.eql(u8, args[1], "name"))
        @import("options").name
    else if (std.mem.eql(u8, args[1], "environment"))
        (if (init.environ_map.get("PATH") != null) "inherited" else "cleared")
    else if (std.mem.eql(u8, args[1], "-")) contents: {
        var reader = Io.File.stdin().readerStreaming(io, &.{});
        break :contents try reader.interface.allocRemaining(arena, .unlimited);
    } else try cwd.readFileAlloc(io, args[1], arena, .unlimited);

    try cwd.writeFile(io, .{ .sub_path = args[2], .data = contents });
    if (args.len == 3) return;
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ args[3], "output.txt" }), .data = contents });
    try Io.File.stdout().writeStreamingAll(io, contents);
    try Io.File.stderr().writeStreamingAll(io, contents);
}
