//! Reads and writes static libraries. A reader accepts the formats of GNU and BSD, also thin ones.

const ARMAG = std.elf.ARMAG;
const ARFMAG = std.elf.ARFMAG;

const Header = extern struct {
    /// Member file name, sometimes / terminated.
    name: [16]u8,
    /// File date, decimal seconds since Epoch.
    date: [12]u8,
    /// User ID, in ASCII format.
    uid: [6]u8,
    /// Group ID, in ASCII format.
    gid: [6]u8,
    /// File mode, in ASCII octal.
    mode: [8]u8,
    /// File size, in ASCII decimal.
    size: [10]u8,
    /// Always contains ARFMAG.
    fmag: [2]u8,

    fn getValue(raw: []const u8) []const u8 {
        return mem.trimEnd(u8, raw, &[_]u8{@as(u8, 0x20)});
    }
};

/// A member of a static library that is written later.
pub const NewMember = struct {
    name: []const u8,
    contents: []const u8,
    symbols: std.ArrayList([]const u8),

    pub fn deinit(member: *NewMember, gpa: Allocator) void {
        gpa.free(member.contents);
        member.symbols.deinit(gpa);
        member.* = undefined;
    }
};

pub const Builder = struct {
    file_names: std.ArrayList(u8) = .empty,
    members: std.ArrayList(u8) = .empty,
    symbol_names: std.ArrayList(u8) = .empty,
    symbol_offsets: std.ArrayList(u32) = .empty,

    pub fn deinit(b: *Builder, gpa: Allocator) void {
        b.file_names.deinit(gpa);
        b.members.deinit(gpa);
        b.symbol_names.deinit(gpa);
        b.symbol_offsets.deinit(gpa);
        b.* = undefined;
    }

    pub fn append(b: *Builder, gpa: Allocator, name: []const u8, data: []const u8) !void {
        var symbols: std.ArrayList([]const u8) = .empty;
        defer symbols.deinit(gpa);
        try definedSymbols(gpa, data, &symbols);
        try b.appendWithSymbols(gpa, name, data, symbols.items);
    }

    pub fn appendWithSymbols(
        b: *Builder,
        gpa: Allocator,
        name: []const u8,
        data: []const u8,
        symbols: []const []const u8,
    ) !void {
        const member_offset: u32 = @intCast(b.members.items.len);
        const name_offset = b.file_names.items.len;

        try b.file_names.appendSlice(gpa, name);
        try b.file_names.appendSlice(gpa, "/\n");

        var name_buf: [16]u8 = undefined;
        const header_name = try std.mem.print(&name_buf, "/{d}", .{name_offset});
        const member_size = @sizeOf(Header) + mem.alignForward(usize, data.len, 2);
        var w: std.Io.Writer = .fixed(try b.members.addManyAsSlice(gpa, member_size));
        try writeHeader(&w, header_name, data.len);
        try w.writeAll(data);
        if (data.len % 2 != 0) try w.writeByte('\n');

        for (symbols) |symbol| {
            try b.symbol_names.appendSlice(gpa, symbol);
            try b.symbol_names.append(gpa, 0);
            try b.symbol_offsets.append(gpa, member_offset);
        }
    }

    pub fn write(b: *Builder, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const symtab_size = 4 + 4 * b.symbol_offsets.items.len + b.symbol_names.items.len;
        const members_offset = ARMAG.len + @sizeOf(Header) + mem.alignForward(usize, symtab_size, 2) +
            @sizeOf(Header) + mem.alignForward(usize, b.file_names.items.len, 2);

        try w.writeAll(ARMAG);

        try writeHeader(w, "/", symtab_size);
        try w.writeInt(u32, @intCast(b.symbol_offsets.items.len), .big);
        for (b.symbol_offsets.items) |offset| try w.writeInt(u32, @intCast(members_offset + offset), .big);
        try w.writeAll(b.symbol_names.items);
        if (symtab_size % 2 != 0) try w.writeByte('\n');

        try writeHeader(w, "//", b.file_names.items.len);
        try w.writeAll(b.file_names.items);
        if (b.file_names.items.len % 2 != 0) try w.writeByte('\n');

        try w.writeAll(b.members.items);
    }
};

/// Appends the names of the global symbols that the object defines, as slices of `data`.
pub fn definedSymbols(gpa: Allocator, data: []const u8, symbols: *std.ArrayList([]const u8)) !void {
    var reader: std.Io.Reader = .fixed(data);
    const magic = reader.take(4) catch |err| switch (err) {
        error.EndOfStream => return error.BadObjectMagic,
        else => return error.ReadFailed,
    };
    if (!mem.eql(u8, magic, &std.wasm.magic)) return error.BadObjectMagic;
    const version = reader.take(4) catch |err| switch (err) {
        error.EndOfStream => return error.BadObjectMagic,
        else => return error.ReadFailed,
    };
    if (!mem.eql(u8, version, &std.wasm.version)) return error.BadObjectMagic;

    while (reader.seek < data.len) {
        const section_tag = try reader.takeEnum(std.wasm.Section, .little);
        const section_len = try reader.takeLeb128(u32);
        var section: std.Io.Reader = .fixed(try reader.take(section_len));
        if (section_tag != .custom) continue;

        const section_name = try readBytes(&section);
        if (mem.eql(u8, section_name, "linking")) {
            const section_version = try section.takeLeb128(u32);
            if (section_version != 2) return error.UnsupportedVersion;

            while (section.seek < section.buffer.len) {
                const sub_type = try section.takeLeb128(u8);
                const payload_len = try section.takeLeb128(u32);

                var symtab: std.Io.Reader = .fixed(try section.take(payload_len));
                if (sub_type != @backingInt(Object.SubsectionType.symbol_table)) continue;

                const count = try symtab.takeLeb128(u32);
                for (0..count) |_| {
                    const tag = try symtab.takeEnum(Object.Symbol.Tag, .little);
                    const flags = try symtab.takeLeb128(u32);
                    const symbol_flags: Wasm.SymbolFlags = @bitCast(flags);

                    var name: []const u8 = undefined;
                    switch (tag) {
                        .data => {
                            name = try readBytes(&symtab);
                            if (!symbol_flags.undefined) {
                                _ = try symtab.takeLeb128(u32);
                                _ = try symtab.takeLeb128(u64);
                                _ = try symtab.takeLeb128(u64);
                            }
                        },
                        .section => {
                            _ = try symtab.takeLeb128(u32);
                            continue;
                        },
                        .function, .global, .tag, .table => {
                            _ = try symtab.takeLeb128(u32);
                            if (!symbol_flags.undefined or symbol_flags.explicit_name) {
                                name = try readBytes(&symtab);
                            }
                        },
                    }

                    if (!symbol_flags.undefined and symbol_flags.binding != .local) {
                        if (mem.findScalar(u8, name, 0) != null) return error.MalformedObject;
                        try symbols.append(gpa, name);
                    }
                }
            }
            return;
        }
    }
    return error.MissingLinkingSection;
}

fn writeHeader(w: *std.Io.Writer, name: []const u8, size: usize) std.Io.Writer.Error!void {
    var header: Header = .{
        .name = @splat(' '),
        .date = "0           ".*,
        .uid = "0     ".*,
        .gid = "0     ".*,
        .mode = "644     ".*,
        .size = @splat(' '),
        .fmag = ARFMAG.*,
    };
    @memcpy(header.name[0..name.len], name);
    _ = std.mem.print(&header.size, "{d}", .{size}) catch unreachable;
    try w.writeAll(mem.asBytes(&header));
}

fn readBytes(reader: *std.Io.Reader) ![]const u8 {
    const len = try reader.takeLeb128(u32);
    return reader.take(len);
}

pub const Kind = enum {
    object,
    bitcode,
    other,

    pub fn of(contents: []const u8) Kind {
        // Not a component, which has another version.
        if (mem.startsWith(u8, contents, &std.wasm.magic ++ &std.wasm.version)) return .object;
        if (link.isLlvmBitcode(contents)) return .bitcode;
        return .other;
    }
};

pub const Member = struct {
    /// If the archive is thin, the path of the file, relative to the directory of the archive.
    name: []const u8,
    /// Empty if the archive is thin.
    contents: []const u8,
    /// The symbol table refers to the member with this offset.
    offset: u64,
};

/// Walks the members, except for the symbol table and the table of long names.
pub const Iterator = struct {
    bytes: []const u8,
    is_thin: bool,
    pos: usize,
    long_names: []const u8 = "",
    /// Complete after the first member.
    symbol_table: SymbolTable = .{},

    pub fn init(bytes: []const u8) error{BadArchiveMagic}!Iterator {
        const is_thin = isThin(bytes);
        if (!is_thin and !mem.startsWith(u8, bytes, ARMAG)) return error.BadArchiveMagic;
        return .{ .bytes = bytes, .is_thin = is_thin, .pos = ARMAG.len };
    }

    pub fn next(it: *Iterator) error{MalformedArchive}!?Member {
        while (it.pos < it.bytes.len) {
            const offset = it.pos;
            if (it.bytes.len - offset < @sizeOf(Header)) return error.MalformedArchive;
            const header = mem.bytesAsValue(Header, it.bytes[offset..][0..@sizeOf(Header)]);
            if (!mem.eql(u8, &header.fmag, ARFMAG)) return error.MalformedArchive;
            const size = std.fmt.parseInt(u64, mem.trim(u8, &header.size, " "), 10) catch return error.MalformedArchive;
            const raw_name = Header.getValue(&header.name);
            const is_table = mem.eql(u8, raw_name, "/") or mem.eql(u8, raw_name, "/SYM64/") or mem.eql(u8, raw_name, "//");

            const start = offset + @sizeOf(Header);
            var contents: []const u8 = "";
            if (is_table or !it.is_thin) {
                if (size > it.bytes.len - start) return error.MalformedArchive;
                contents = it.bytes[start..][0..@intCast(size)];
            }
            it.pos = mem.alignForward(usize, start + contents.len, 2);

            if (mem.eql(u8, raw_name, "//")) {
                it.long_names = contents;
            } else if (is_table) {
                it.symbol_table = .{ .format = if (raw_name.len == 1) .gnu32 else .gnu64, .bytes = contents };
            }
            if (is_table) continue;

            const name = if (mem.cutPrefix(u8, raw_name, "#1/")) |len_string| name: {
                // BSD: the name comes before the contents.
                const len = std.fmt.parseInt(usize, len_string, 10) catch return error.MalformedArchive;
                if (len > contents.len) return error.MalformedArchive;
                defer contents = withoutPadding(contents[len..]);
                break :name mem.sliceTo(contents[0..len], 0);
            } else if (mem.cutPrefix(u8, raw_name, "/")) |index_string| name: {
                const index = std.fmt.parseInt(usize, index_string, 10) catch return error.MalformedArchive;
                if (index >= it.long_names.len) return error.MalformedArchive;
                break :name mem.trimEnd(u8, mem.sliceTo(it.long_names[index..], '\n'), "/");
            } else mem.trimEnd(u8, raw_name, "/");
            if (mem.findScalar(u8, name, 0) != null) return error.MalformedArchive;

            // GNU ends the name of a member with a slash, so it can also be called like that.
            const table_name = if (mem.startsWith(u8, raw_name, "#1/")) name else raw_name;
            if (bsd_symbol_tables.get(table_name)) |format| {
                it.symbol_table = .{ .format = format, .bytes = contents };
                continue;
            }
            return .{ .name = name, .contents = contents, .offset = offset };
        }
        return null;
    }
};

const bsd_symbol_tables: std.StaticStringMap(SymbolTable.Format) = .initComptime(.{
    .{ "__.SYMDEF", .bsd32 },
    .{ "__.SYMDEF SORTED", .bsd32 },
    .{ "__.SYMDEF_64", .bsd64 },
    .{ "__.SYMDEF_64 SORTED", .bsd64 },
});

pub fn isThin(bytes: []const u8) bool {
    return mem.startsWith(u8, bytes, "!<thin>\n");
}

/// The path of the file that a thin archive has instead of the contents of a member.
pub fn thinMemberPath(arena: Allocator, archive_path: Path, name: []const u8) Allocator.Error!Path {
    if (std.fs.path.isAbsolute(name)) return .initCwd(name);
    const directory = std.fs.path.dirname(archive_path.sub_path) orelse "";
    return .{
        .root_dir = archive_path.root_dir,
        .sub_path = try std.fs.path.join(arena, &.{ directory, name }),
    };
}

/// Archives for Darwin align their members with newlines, which count as contents. A module cannot
/// end with them after its last section, because the id of a code section is the same byte.
fn withoutPadding(contents: []const u8) []const u8 {
    if (Kind.of(contents) != .object) return contents;
    var pos: usize = std.wasm.magic.len + std.wasm.version.len;
    while (pos < contents.len) {
        const rest = contents[pos..];
        if (rest.len < 8 and mem.allEqual(u8, rest, '\n')) return contents[0..pos];
        var reader: std.Io.Reader = .fixed(rest[1..]);
        const section_len = reader.takeLeb128(u32) catch return contents;
        pos += 1 + reader.seek + section_len;
    }
    return contents;
}

/// Tells which member defines a symbol. Only needed for members that the linker cannot read itself.
pub const SymbolTable = struct {
    format: Format = .gnu32,
    bytes: []const u8 = "",

    pub const Format = enum { gnu32, gnu64, bsd32, bsd64 };

    pub const Entry = struct {
        name: []const u8,
        /// `Member.offset`
        offset: u64,
    };

    pub fn read(table: SymbolTable, gpa: Allocator) error{ OutOfMemory, MalformedArchive }![]Entry {
        return switch (table.format) {
            .gnu32 => readGnu(u32, table.bytes, gpa),
            .gnu64 => readGnu(u64, table.bytes, gpa),
            .bsd32 => readBsd(u32, table.bytes, gpa),
            .bsd64 => readBsd(u64, table.bytes, gpa),
        };
    }

    /// The number of symbols, their offsets, and their names.
    fn readGnu(comptime Int: type, bytes: []const u8, gpa: Allocator) error{ OutOfMemory, MalformedArchive }![]Entry {
        const int_size = @sizeOf(Int);
        if (bytes.len == 0) return &.{};
        if (bytes.len < int_size) return error.MalformedArchive;
        const count = mem.readInt(Int, bytes[0..int_size], .big);
        if (count > (bytes.len - int_size) / int_size) return error.MalformedArchive;
        const entries = try gpa.alloc(Entry, @intCast(count));
        errdefer gpa.free(entries);
        var names = bytes[int_size * (1 + entries.len) ..];
        for (entries, 1..) |*entry, i| {
            const len = mem.findScalar(u8, names, 0) orelse return error.MalformedArchive;
            entry.* = .{
                .name = names[0..len],
                .offset = mem.readInt(Int, bytes[int_size * i ..][0..int_size], .big),
            };
            names = names[len + 1 ..];
        }
        return entries;
    }

    /// The size of an array with an offset of a name and of a member for each symbol, the array,
    /// and the size of the names.
    fn readBsd(comptime Int: type, bytes: []const u8, gpa: Allocator) error{ OutOfMemory, MalformedArchive }![]Entry {
        const int_size = @sizeOf(Int);
        if (bytes.len < 2 * int_size) return error.MalformedArchive;
        const array_size = mem.readInt(Int, bytes[0..int_size], .little);
        if (array_size > bytes.len - 2 * int_size) return error.MalformedArchive;
        const array = bytes[int_size..][0..@intCast(array_size)];
        const names = bytes[int_size + array.len + int_size ..];
        const entries = try gpa.alloc(Entry, array.len / (2 * int_size));
        errdefer gpa.free(entries);
        for (entries, 0..) |*entry, i| {
            const pair = array[2 * int_size * i ..];
            const name_offset = mem.readInt(Int, pair[0..int_size], .little);
            if (name_offset >= names.len) return error.MalformedArchive;
            entry.* = .{
                .name = mem.sliceTo(names[@intCast(name_offset)..], 0),
                .offset = mem.readInt(Int, pair[int_size..][0..int_size], .little),
            };
        }
        return entries;
    }
};

fn testArchive(comptime members: []const struct { []const u8, []const u8 }) []const u8 {
    comptime {
        var bytes: []const u8 = ARMAG;
        for (members) |member| {
            const name, const contents = member;
            var buffer: [@sizeOf(Header)]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buffer);
            writeHeader(&w, name, contents.len) catch unreachable;
            const header = buffer;
            bytes = bytes ++ &header ++ contents ++ (if (contents.len % 2 != 0) "\n" else "");
        }
        return bytes;
    }
}

test "Iterator reads GNU and BSD archives" {
    const gpa = std.testing.allocator;
    const module = "\x00asm\x01\x00\x00\x00";

    // An empty archive, and one without any table.
    var it: Iterator = try .init(ARMAG);
    try std.testing.expectEqual(null, try it.next());
    it = try .init(comptime testArchive(&.{ .{ "a.o/", module }, .{ "__.SYMDEF/", "BC\xc0\xde!" } }));
    const a = (try it.next()).?;
    try std.testing.expectEqualStrings("a.o", a.name);
    try std.testing.expectEqualStrings(module, a.contents);
    try std.testing.expectEqual(ARMAG.len, a.offset);
    const b = (try it.next()).?;
    try std.testing.expectEqualStrings("__.SYMDEF", b.name);
    try std.testing.expectEqual(.bitcode, Kind.of(b.contents));
    try std.testing.expectEqual(.object, Kind.of(a.contents));
    try std.testing.expectEqual(.other, Kind.of("\x00asm\x0d\x00\x01\x00"));
    try std.testing.expectEqual(null, try it.next());

    // Long names and both symbol tables of GNU.
    const tables = [_]struct { []const u8, []const u8 }{
        .{ "/", "\x00\x00\x00\x02" ++ "\x00\x00\x00\x07" ++ "\x00\x00\x00\x09" ++ "one\x00two\x00" },
        .{ "/SYM64/", "\x00\x00\x00\x00\x00\x00\x00\x02" ++ "\x00\x00\x00\x00\x00\x00\x00\x07" ++
            "\x00\x00\x00\x00\x00\x00\x00\x09" ++ "one\x00two\x00" },
    };
    inline for (tables) |table| {
        it = try .init(comptime testArchive(&.{ table, .{ "//", "a/\na_long_member_name.o/\n" }, .{ "/3", module } }));
        try std.testing.expectEqualStrings("a_long_member_name.o", (try it.next()).?.name);
        const entries = try it.symbol_table.read(gpa);
        defer gpa.free(entries);
        try std.testing.expectEqual(2, entries.len);
        try std.testing.expectEqualStrings("two", entries[1].name);
        try std.testing.expectEqual(9, entries[1].offset);
    }

    // Darwin's `ar` aligns the module with newlines.
    it = try .init(comptime testArchive(&.{
        .{ "#1/12", "__.SYMDEF\x00\x00\x00" ++ "\x08\x00\x00\x00" ++ "\x01\x00\x00\x00" ++ "\x44\x00\x00\x00" ++
            "\x05\x00\x00\x00" ++ "\x00one\x00" },
        .{ "#1/8", "name.o\x00\x00" ++ module ++ "\x00\x01\x0a" ++ "\n\n\n\n\n" },
    }));
    const member = (try it.next()).?;
    try std.testing.expectEqualStrings("name.o", member.name);
    try std.testing.expectEqualStrings(module ++ "\x00\x01\x0a", member.contents);
    const entries = try it.symbol_table.read(gpa);
    defer gpa.free(entries);
    try std.testing.expectEqualStrings("one", entries[0].name);
    try std.testing.expectEqual(0x44, entries[0].offset);
}

test "malformed archives" {
    const gpa = std.testing.allocator;

    try std.testing.expectError(error.BadArchiveMagic, Iterator.init(&.{}));
    try std.testing.expectError(error.BadArchiveMagic, Iterator.init("!<arch>"));

    const cases = comptime [_][]const u8{
        ARMAG ++ "x",
        // The contents end after the file.
        testArchive(&.{.{ "a.o/", "0123456789" }})[0 .. ARMAG.len + @sizeOf(Header) + 4],
        // No table of long names, and an offset behind it.
        testArchive(&.{.{ "/0", "" }}),
        testArchive(&.{ .{ "//", "a.o/\n" }, .{ "/5", "" } }),
        testArchive(&.{.{ "/x", "" }}),
        // The name is longer than the member.
        testArchive(&.{.{ "#1/9", "12345678" }}),
    };
    for (cases) |bytes| {
        var it: Iterator = try .init(bytes);
        try std.testing.expectError(error.MalformedArchive, it.next());
    }

    const tables = [_]SymbolTable{
        .{ .format = .gnu32, .bytes = "\x00\x00" },
        // More symbols than fit, also if the size of the offsets overflows.
        .{ .format = .gnu32, .bytes = "\x00\x00\x00\x02" ++ "\x00\x00\x00\x07" },
        .{ .format = .gnu32, .bytes = "\x40\x00\x00\x00" },
        .{ .format = .gnu64, .bytes = "\x20\x00\x00\x00\x00\x00\x00\x00" },
        .{ .format = .gnu32, .bytes = "\x00\x00\x00\x01" ++ "\x00\x00\x00\x07" ++ "one" },
        .{ .format = .bsd32, .bytes = "\x08\x00\x00\x00" ++ "\x01\x00\x00\x00" },
        .{ .format = .bsd32, .bytes = "\x08\x00\x00\x00" ++ "\x09\x00\x00\x00" ++ "\x44\x00\x00\x00" ++ "\x01\x00\x00\x00" ++ "\x00" },
    };
    for (tables) |table| try std.testing.expectError(error.MalformedArchive, table.read(gpa));

    var builder: Builder = .{};
    defer builder.deinit(gpa);
    try std.testing.expectError(error.BadObjectMagic, builder.append(gpa, "empty.o", &.{}));
    try std.testing.expectError(error.BadObjectMagic, builder.append(gpa, "short.o", "\x00asm"));
}
const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const Path = std.Build.Cache.Path;

const link = @import("../../link.zig");
const Wasm = @import("../Wasm.zig");
const Object = @import("Object.zig");
