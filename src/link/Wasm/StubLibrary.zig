//! A list of symbols that the host defines, so the output can import them.
//!
//! Emscripten writes the symbols of its JavaScript libraries to a text file that starts with `#STUB`.
//! After a symbol, it can name others that the JavaScript code needs from the program, which then
//! has to export them. The file `libx.imports` next to `libx.a` only has the names of symbols.

const StubLibrary = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = std.Build.Cache.Path;

path: Path,
/// What the host needs for each symbol. All names point to the content of the file.
symbols: std.array_hash_map.String([]const []const u8) = .empty,
arena: std.heap.ArenaAllocator.State = .{},

pub const Format = enum { stub, imports };

pub const magic = "#STUB";

pub fn deinit(library: *StubLibrary, gpa: Allocator) void {
    library.symbols.deinit(gpa);
    library.arena.promote(gpa).deinit();
    library.* = undefined;
}

pub fn parse(gpa: Allocator, path: Path, content: []const u8, format: Format) (Allocator.Error || error{InvalidText})!StubLibrary {
    if (std.mem.findScalar(u8, content, 0) != null) return error.InvalidText;
    var library: StubLibrary = .{ .path = path };
    errdefer library.symbols.deinit(gpa);
    var arena_allocator: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    while (lines.next()) |untrimmed| {
        const line = trim(untrimmed);
        if (line.len == 0 or line[0] == '#') continue;
        const name, const list = switch (format) {
            .stub => std.mem.cutScalar(u8, line, ':') orelse .{ line, "" },
            .imports => .{ line, "" },
        };
        var dependencies: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, list, ',');
        while (it.next()) |dependency| {
            if (trim(dependency).len != 0) try dependencies.append(arena, trim(dependency));
        }
        try library.symbols.put(gpa, trim(name), dependencies.items);
    }
    library.arena = arena_allocator.state;
    return library;
}

/// The path of the list that belongs to a static library, if there is one.
pub fn importsPath(arena: Allocator, archive_path: Path) Allocator.Error!Path {
    const extension = std.fs.path.extension(archive_path.sub_path);
    const stem = archive_path.sub_path[0 .. archive_path.sub_path.len - extension.len];
    return .{ .root_dir = archive_path.root_dir, .sub_path = try std.mem.concat(arena, u8, &.{ stem, ".imports" }) };
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, &std.ascii.whitespace);
}

test parse {
    const gpa = std.testing.allocator;
    const path: Path = .initCwd("libstub.so");
    var stub = try parse(gpa, path, "#STUB\n# comment\r\nfirst: a, b\r\n\nsecond\nthird :c,\n", .stub);
    defer stub.deinit(gpa);
    try std.testing.expectEqual(3, stub.symbols.count());
    try std.testing.expectEqual(2, stub.symbols.get("first").?.len);
    try std.testing.expectEqualStrings("b", stub.symbols.get("first").?[1]);
    try std.testing.expectEqual(0, stub.symbols.get("second").?.len);
    try std.testing.expectEqualStrings("c", stub.symbols.get("third").?[0]);

    var imports = try parse(gpa, path, "wasi:cli/run@0.2.6#run\n", .imports);
    defer imports.deinit(gpa);
    try std.testing.expect(imports.symbols.contains("wasi:cli/run@0.2.6#run"));
    try std.testing.expectError(error.InvalidText, parse(gpa, path, "a\x00b\x00", .imports));
}
