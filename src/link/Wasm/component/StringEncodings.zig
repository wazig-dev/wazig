//! How the functions that the worlds of a program import and export encode their strings. Bindings say it in
//! the metadata for their world, so one module can have worlds with different encodings, as in wit-component.
//! Functions that no world has, such as those of WASI that libc calls, use UTF-8.

const StringEncodings = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const metadata_decode = @import("wit/metadata_decode.zig");
const StringEncoding = @import("types.zig").StringEncoding;

/// Empty if everything uses UTF-8.
functions: std.HashMapUnmanaged(Function, Encoding, Context, std.hash_map.default_max_load_percentage) = .empty,

const Function = struct {
    is_export: bool,
    /// Also `metadata_decode.root_name`.
    interface: []const u8,
    name: []const u8,
};

pub const Encoding = struct {
    value: StringEncoding = .utf8,
    /// What another world has for the same function, if it is different.
    other: ?StringEncoding = null,
};

const Context = struct {
    pub fn hash(_: Context, function: Function) u64 {
        var hasher: std.hash.Wyhash = .init(@intFromBool(function.is_export));
        hasher.update(function.interface);
        hasher.update("#");
        hasher.update(function.name);
        return hasher.final();
    }

    pub fn eql(_: Context, a: Function, b: Function) bool {
        return a.is_export == b.is_export and std.mem.eql(u8, a.interface, b.interface) and
            std.mem.eql(u8, a.name, b.name);
    }
};

pub fn add(
    encodings: *StringEncodings,
    arena: Allocator,
    world: metadata_decode.DecodedWorld,
    encoding: StringEncoding,
) error{OutOfMemory}!void {
    for (try world.externsWithRoot(arena)) |ext| for (ext.funcs) |func| {
        const gop = try encodings.functions.getOrPut(arena, .{
            .is_export = ext.is_export,
            .interface = ext.qualified_name,
            .name = func.name,
        });
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .value = encoding };
        } else if (gop.value_ptr.value != encoding) {
            gop.value_ptr.other = encoding;
        }
    };
}

/// For a function that only libc or the standard library import.
pub fn useUtf8(encodings: *StringEncodings, interface: []const u8, name: []const u8) void {
    const encoding = encodings.functions.getPtr(.{ .is_export = false, .interface = interface, .name = name });
    if (encoding) |e| e.* = .{};
}

/// For an import of bindings. If no world has that version of the interface, they use the encoding of `compatible`.
pub fn addVersion(
    encodings: *StringEncodings,
    arena: Allocator,
    interface: []const u8,
    compatible: []const u8,
    name: []const u8,
) error{OutOfMemory}!void {
    const encoding = encodings.get(false, compatible, name);
    const gop = try encodings.functions.getOrPut(arena, .{ .is_export = false, .interface = interface, .name = name });
    if (!gop.found_existing) gop.value_ptr.* = encoding;
}

pub fn get(encodings: StringEncodings, is_export: bool, interface: []const u8, name: []const u8) Encoding {
    return encodings.functions.get(.{ .is_export = is_export, .interface = interface, .name = name }) orelse .{};
}

/// Returns `world` with the encoding of each function.
pub fn apply(
    encodings: StringEncodings,
    arena: Allocator,
    world: metadata_decode.DecodedWorld,
) error{OutOfMemory}!metadata_decode.DecodedWorld {
    if (encodings.functions.count() == 0) return world;
    var result = world;
    const externs = try arena.dupe(metadata_decode.WorldExtern, world.externs);
    for (externs) |*ext| {
        const funcs = try arena.dupe(metadata_decode.FuncRef, ext.funcs);
        for (funcs) |*func| func.string_encoding = encodings.get(ext.is_export, ext.qualified_name, func.name).value;
        ext.funcs = funcs;
    }
    const func_externs = try arena.dupe(metadata_decode.FuncExtern, world.func_externs);
    for (func_externs) |*func| {
        func.string_encoding = encodings.get(func.is_export, metadata_decode.root_name, func.name).value;
    }
    result.externs = externs;
    result.func_externs = func_externs;
    return result;
}
