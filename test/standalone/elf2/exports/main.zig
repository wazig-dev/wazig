//! Gets the path of the library.

const std = @import("std");
const printf = std.c.printf;

extern fn zigFunction() c_int;
extern var zig_variable: c_int;
extern fn cFunction() c_int;
extern var c_variable: c_int;
extern const c_constant: c_int;
extern threadlocal var c_threadlocal: c_int;
extern fn cWeak() c_int;
extern fn cProtected() c_int;

/// Only the library uses it.
export fn fromProgram() c_int {
    return 0;
}

/// Nothing uses it, but with `-rdynamic` it is for plugins.
export fn forPlugins() c_int {
    return 9;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const library = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);

    _ = printf("zig %d %d, ", zigFunction(), zig_variable);
    _ = printf("c %d %d %d %d ", cFunction(), c_variable, c_constant, c_threadlocal);
    _ = printf("%d %d, ", cWeak(), cProtected());
    _ = printf("unused %d, ", @as(c_int, @intFromBool(std.mem.find(u8, library, "a hidden function") != null)));
    const for_plugins: ?*const fn () callconv(.c) c_int = @ptrCast(std.c.dlsym(null, "forPlugins"));
    _ = printf("plugins %d\n", if (for_plugins) |function| function() else 0);
}
