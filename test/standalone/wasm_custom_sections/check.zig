//! Checks the custom sections of a WebAssembly module. Arguments after its path:
//!
//! - `section=<name>:<contents>`, where dots are zero bytes, `no-section=<name>`
//! - `producer=<field>:<name>`, `no-producer=<field>:<name>`
//! - `feature=<name>`, `no-feature=<name>`
//! - `build-id=<length>:<first digit of byte 6>`, which is the version if it is a UUID
//! - `export=<function>`
//! - `references`: the values in the section of references.c are right
//! - `debug-references=<count>`: the same for trap.c. The first ones are functions that the module
//!   does not have. It must not look like real code is there.

const std = @import("std");
const mem = std.mem;
const wasm = std.wasm;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    var module: Module = .{ .arena = arena };
    try module.parse(bytes);
    for (args[2..]) |arg| {
        module.check(arg) catch |err| {
            std.log.err("{s}: {s}: {t}", .{ args[1], arg, err });
            std.process.exit(1);
        };
    }
}

const Module = struct {
    arena: mem.Allocator,
    custom: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    imported_functions: u32 = 0,
    exports: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// Where the body of each function is, counted from the start of the contents of the code section.
    functions: std.ArrayList(usize) = .empty,
    data: std.ArrayList(struct { address: u32, bytes: []const u8 }) = .empty,

    fn parse(m: *Module, bytes: []const u8) !void {
        var file: Reader = .{ .bytes = bytes, .pos = 8 };
        while (file.pos < bytes.len) {
            const id: wasm.Section = @fromBackingInt(try file.byte());
            var r: Reader = .{ .bytes = try file.name() };
            switch (id) {
                .custom => {
                    const gop = try m.custom.getOrPut(m.arena, try r.name());
                    if (gop.found_existing) return error.TwoSectionsWithTheSameName;
                    gop.value_ptr.* = r.bytes[r.pos..];
                },
                .@"export" => for (0..try r.number()) |_| {
                    const name = try r.name();
                    const kind = try r.byte();
                    const index = try r.number();
                    if (kind == 0) try m.exports.put(m.arena, name, index);
                },
                .code => for (0..try r.number()) |_| {
                    const size = try r.number();
                    try m.functions.append(m.arena, r.pos);
                    r.pos += size;
                },
                .data => for (0..try r.number()) |_| {
                    const kind = try r.byte();
                    if (kind == 1) { // It has no address.
                        _ = try r.name();
                        continue;
                    }
                    if (kind != 0 or try r.byte() != 0x41) return error.UnsupportedDataSegment;
                    const address = try r.number();
                    if (try r.byte() != 0x0b) return error.UnsupportedDataSegment;
                    try m.data.append(m.arena, .{ .address = address, .bytes = try r.name() });
                },
                .import => return error.UnsupportedImport,
                else => {},
            }
        }
    }

    fn check(m: *Module, arg: []const u8) !void {
        if (mem.eql(u8, arg, "references")) return m.checkReferences();
        const kind, const value = mem.cut(u8, arg, "=").?;
        const name, const rest = mem.cutScalarLast(u8, value, ':') orelse .{ value, "" };

        if (mem.eql(u8, kind, "section")) {
            // The name can have colons, but the contents of the tests have none.
            const contents = try m.arena.dupe(u8, m.custom.get(name) orelse return error.MissingSection);
            mem.replaceScalar(u8, contents, 0, '.');
            if (!mem.eql(u8, contents, rest)) {
                std.log.err("the section has '{s}'", .{contents});
                return error.WrongContents;
            }
        } else if (mem.eql(u8, kind, "no-section")) {
            if (m.custom.contains(name)) return error.UnexpectedSection;
        } else if (mem.eql(u8, kind, "export")) {
            if (!m.exports.contains(name)) return error.MissingExport;
        } else if (mem.eql(u8, kind, "producer")) {
            if (!try m.hasProducer(name, rest)) return error.MissingProducer;
        } else if (mem.eql(u8, kind, "no-producer")) {
            if (try m.hasProducer(name, rest)) return error.UnexpectedProducer;
        } else if (mem.eql(u8, kind, "feature")) {
            if (!try m.hasFeature(name)) return error.MissingFeature;
        } else if (mem.eql(u8, kind, "no-feature")) {
            if (try m.hasFeature(name)) return error.UnexpectedFeature;
        } else if (mem.eql(u8, kind, "build-id")) {
            var r: Reader = .{ .bytes = m.custom.get("build_id") orelse return error.MissingSection };
            const id = try r.name();
            if (r.pos != r.bytes.len) return error.TrailingBytes;
            if (id.len != try std.fmt.parseInt(usize, name, 10)) return error.WrongLength;
            if (rest.len != 0 and std.fmt.digitToChar(id[6] >> 4, .lower) != rest[0]) return error.WrongVersion;
        } else if (mem.eql(u8, kind, "debug-references")) {
            try m.checkDebugReferences(try std.fmt.parseInt(usize, name, 10));
        } else unreachable;
    }

    fn hasProducer(m: *Module, wanted_field: []const u8, wanted: []const u8) !bool {
        var r: Reader = .{ .bytes = m.custom.get("producers") orelse return error.MissingSection };
        var found = false;
        for (0..try r.number()) |_| {
            const field = try r.name();
            for (0..try r.number()) |_| {
                const name = try r.name();
                _ = try r.name(); // version
                if (mem.eql(u8, field, wanted_field) and mem.eql(u8, name, wanted)) {
                    if (found) return error.Repeated;
                    found = true;
                }
            }
        }
        if (r.pos != r.bytes.len) return error.TrailingBytes;
        return found;
    }

    fn hasFeature(m: *Module, wanted: []const u8) !bool {
        var r: Reader = .{ .bytes = m.custom.get("target_features") orelse return error.MissingSection };
        var found = false;
        for (0..try r.number()) |_| {
            if (try r.byte() != '+') return error.WrongPrefix;
            if (mem.eql(u8, try r.name(), wanted)) found = true;
        }
        if (r.pos != r.bytes.len) return error.TrailingBytes;
        return found;
    }

    fn checkReferences(m: *Module) !void {
        const section = m.custom.get("references") orelse return error.MissingSection;
        const earlier = "earlier;";
        if (!mem.startsWith(u8, section, earlier)) return error.WrongContents;
        var values: [6]u32 = undefined;
        for (&values, 0..) |*value, i| value.* = mem.readInt(u32, section[earlier.len + i * 4 ..][0..4], .little);
        const offset, const index, const local_offset, const local_index, const address, const here = values;

        const target = m.exports.get("target") orelse return error.MissingExport;
        if (index != target) return error.WrongFunctionIndex;
        if (offset != m.functions.items[target]) return error.WrongFunctionOffset;
        if (local_index == index or local_offset != m.functions.items[local_index]) return error.WrongLocalFunction;
        if (!mem.eql(u8, "here", section[here..])) return error.WrongSectionOffset;
        for (m.data.items) |segment| {
            if (address < segment.address or address - segment.address >= segment.bytes.len) continue;
            if (!mem.startsWith(u8, segment.bytes[address - segment.address ..], "text\x00")) return error.WrongAddress;
            break;
        } else return error.WrongAddress;
    }

    fn checkDebugReferences(m: *Module, removed: usize) !void {
        const section = m.custom.get(".debug_references") orelse return error.MissingSection;
        const values = try m.arena.alloc(u32, section.len / 4);
        for (values, 0..) |*value, i| value.* = mem.readInt(u32, section[i * 4 ..][0..4], .little);
        if (values.len != removed + 2) return error.WrongLength;
        for (values[0..removed]) |value| if (value != 0xffffffff) return error.WrongMarker;
        if (values[removed] != m.functions.items[values[removed + 1]]) return error.WrongFunctionOffset;

        // -1 has a meaning of its own in this section.
        const ranges = m.custom.get(".debug_ranges") orelse return error.MissingSection;
        if (mem.find(u8, ranges, "\xfe\xff\xff\xff\xfe\xff\xff\xff") == null) return error.WrongMarker;
        if (mem.find(u8, ranges, "\xff\xff\xff\xff") != null) return error.WrongMarker;
    }
};

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn byte(r: *Reader) !u8 {
        if (r.pos >= r.bytes.len) return error.EndOfStream;
        defer r.pos += 1;
        return r.bytes[r.pos];
    }

    fn number(r: *Reader) !u32 {
        var fixed: std.Io.Reader = .fixed(r.bytes[r.pos..]);
        defer r.pos += fixed.seek;
        return fixed.takeLeb128(u32);
    }

    /// Bytes with their length before them.
    fn name(r: *Reader) ![]const u8 {
        const len = try r.number();
        if (len > r.bytes.len - r.pos) return error.EndOfStream;
        defer r.pos += len;
        return r.bytes[r.pos..][0..len];
    }
};
