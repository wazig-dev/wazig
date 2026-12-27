const std = @import("std");

noinline fn marker() void {
    std.mem.doNotOptimizeAway(0);
}

pub fn main(init: std.process.Init) !void {
    std.mem.doNotOptimizeAway(Added.method(41));

    var self_info: std.debug.SelfInfo = .init;
    defer self_info.deinit(init.io);

    const gpa = std.debug.getDebugInfoAllocator();
    var symbols: std.ArrayList(std.debug.Symbol) = .empty;
    defer symbols.deinit(gpa);
    var text_arena: std.heap.ArenaAllocator = .init(gpa);
    defer text_arena.deinit();

    try self_info.getSymbols(
        init.io,
        gpa,
        text_arena.allocator(),
        @intFromPtr(&marker),
        false,
        &symbols,
    );
    const location = symbols.items[0].source_location.?;

    var buffer: [128]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{s}:{d}\n", .{ std.fs.path.basename(location.file_name), location.line });
    try stdout.interface.flush();
}

const Added = struct {
    noinline fn method(value: u8) u8 {
        return value + 1;
    }
};
