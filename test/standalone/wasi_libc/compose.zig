//! Makes one component of two: `compose PROVIDER USER INTERFACE FUNCTION OUTPUT`. The provider exports the interface, and
//! the user imports it. They must not import anything else. The new component exports the function of the user.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const interface = try withLength(arena, args[3]);
    const function = try withLength(arena, args[4]);

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("\x00asm\x0d\x00\x01\x00");
    for (args[1..3]) |path| {
        try writeSection(w, .component, try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited));
    }
    // Instance 0 is the provider, 1 is its interface, and 2 is the user.
    try writeSection(w, .instance, "\x01\x00\x00\x00");
    try writeSection(w, .alias, try std.mem.concat(arena, u8, &.{ "\x01\x05\x00\x00", interface }));
    try writeSection(w, .instance, try std.mem.concat(arena, u8, &.{ "\x01\x00\x01\x01", interface, "\x05\x01" }));
    try writeSection(w, .alias, try std.mem.concat(arena, u8, &.{ "\x01\x01\x00\x02", function }));
    try writeSection(w, .@"export", try std.mem.concat(arena, u8, &.{ "\x01\x00", function, "\x01\x00\x00" }));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[5], .data = out.written() });
}

const Section = enum(u8) { component = 4, instance = 5, alias = 6, @"export" = 11 };

fn writeSection(w: *std.Io.Writer, section: Section, contents: []const u8) !void {
    try w.writeByte(@backingInt(section));
    try w.writeUleb128(contents.len);
    try w.writeAll(contents);
}

fn withLength(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ &.{@as(u7, @intCast(name.len))}, name });
}
