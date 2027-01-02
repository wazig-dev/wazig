const std = @import("std");

extern fn object(c_int) c_int;
extern fn library(c_int) c_int;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    _ = if (std.mem.eql(u8, args[1], "object")) object(0) else library(0);
}
