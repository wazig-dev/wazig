//! The names that a DLL exports. No file can make this read out of bounds.

const Dll = @This();

const std = @import("std");
const coff = std.coff;
const Reader = std.Io.Reader;

data: []const u8,
machine: coff.IMAGE.FILE.MACHINE,
section_table: []const u8,
export_directory: coff.ImageDataDirectory,
export_table: coff.ExportDirectoryTable,

pub const Error = error{InvalidDll};

pub const Export = struct {
    name: []const u8,
    /// The index into the table of names.
    hint: u16,
    type: coff.ImportType,
};

pub fn init(data: []const u8) Error!Dll {
    if (!std.mem.startsWith(u8, data, "MZ")) return error.InvalidDll;
    const signature_offset = std.mem.readInt(u32, (try part(data, 0x3c, 4))[0..4], .little);
    if (!std.mem.eql(u8, try part(data, signature_offset, 4), "PE\x00\x00")) return error.InvalidDll;

    const header_offset = @as(u64, signature_offset) + 4;
    const header = try parse(coff.Header, try part(data, header_offset, @sizeOf(coff.Header)));
    if (!header.flags.DLL) return error.InvalidDll;
    const optional_header_offset = header_offset + @sizeOf(coff.Header);
    const optional_header = try part(data, optional_header_offset, header.size_of_optional_header);
    const magic = try parse(coff.OptionalHeader, optional_header);
    const directories_len: u32, const directories_offset: usize = switch (magic.magic) {
        .PE32 => .{
            (try parse(coff.OptionalHeader.PE32, optional_header)).number_of_rva_and_sizes,
            @sizeOf(coff.OptionalHeader.PE32),
        },
        .@"PE32+" => .{
            (try parse(coff.OptionalHeader.@"PE32+", optional_header)).number_of_rva_and_sizes,
            @sizeOf(coff.OptionalHeader.@"PE32+"),
        },
        _ => return error.InvalidDll,
    };

    var dll: Dll = .{
        .data = data,
        .machine = header.machine,
        .section_table = try part(
            data,
            optional_header_offset + header.size_of_optional_header,
            @as(u64, header.number_of_sections) * @sizeOf(coff.SectionHeader),
        ),
        .export_directory = .{ .virtual_address = 0, .size = 0 },
        .export_table = undefined,
    };
    const index = @backingInt(coff.IMAGE.DIRECTORY_ENTRY.EXPORT);
    if (index < directories_len) dll.export_directory = try parse(
        coff.ImageDataDirectory,
        try part(optional_header, directories_offset + index * @sizeOf(coff.ImageDataDirectory), @sizeOf(coff.ImageDataDirectory)),
    );
    if (dll.export_directory.size != 0) dll.export_table = try parse(
        coff.ExportDirectoryTable,
        try dll.loaded(dll.export_directory.virtual_address, @sizeOf(coff.ExportDirectoryTable)),
    );
    return dll;
}

/// The name that programs import it with. The file can have another name. Asserts that there are exports.
pub fn name(dll: *const Dll) Error![]const u8 {
    std.debug.assert(dll.export_directory.size != 0);
    return dll.string(dll.export_table.name_rva);
}

pub fn exportsLen(dll: *const Dll) Error!u32 {
    if (dll.export_directory.size == 0) return 0;
    // An ordinal has 16 bits.
    if (dll.export_table.number_of_names > std.math.maxInt(u16) + 1) return error.InvalidDll;
    return dll.export_table.number_of_names;
}

pub fn getExport(dll: *const Dll, i: u32) Error!Export {
    const table = &dll.export_table;
    const name_rva = try dll.loadedInt(u32, table.name_pointer_table_rva, i);
    const ordinal = try dll.loadedInt(u16, table.ordinal_table_rva, i);
    if (ordinal >= table.number_of_entries) return error.InvalidDll;
    const address = try dll.loadedInt(u32, table.export_address_table_rva, ordinal);
    // Such an address points to the name of a function in another DLL.
    const is_forwarder = address -% dll.export_directory.virtual_address < dll.export_directory.size;
    return .{
        .name = try dll.string(name_rva),
        .hint = @intCast(i),
        .type = if (is_forwarder or (try dll.section(address)).flags.MEM_EXECUTE) .CODE else .DATA,
    };
}

fn parse(comptime T: type, bytes: []const u8) Error!T {
    var reader: Reader = .fixed(bytes);
    return reader.takeStruct(T, .little) catch return error.InvalidDll;
}

fn part(data: []const u8, offset: u64, len: u64) Error![]const u8 {
    if (offset > data.len or len > data.len - offset) return error.InvalidDll;
    return data[@intCast(offset)..][0..@intCast(len)];
}

fn section(dll: *const Dll, rva: u32) Error!coff.SectionHeader {
    var offset: usize = 0;
    while (offset < dll.section_table.len) : (offset += @sizeOf(coff.SectionHeader)) {
        const header = try parse(coff.SectionHeader, dll.section_table[offset..]);
        if (rva >= header.virtual_address and
            rva - header.virtual_address < @max(header.virtual_size, header.size_of_raw_data)) return header;
    }
    return error.InvalidDll;
}

/// The part of the file that is at an address when the DLL is loaded, up to the end of the section.
fn loadedRest(dll: *const Dll, rva: u32) Error![]const u8 {
    const header = try dll.section(rva);
    const contents = try part(dll.data, header.pointer_to_raw_data, header.size_of_raw_data);
    const offset = rva - header.virtual_address;
    return part(contents, offset, contents.len -| offset);
}

fn loaded(dll: *const Dll, rva: u32, len: u32) Error![]const u8 {
    return part(try dll.loadedRest(rva), 0, len);
}

fn loadedInt(dll: *const Dll, comptime T: type, table_rva: u32, i: u32) Error!T {
    const offset = std.math.mul(u32, i, @sizeOf(T)) catch return error.InvalidDll;
    const rva = std.math.add(u32, table_rva, offset) catch return error.InvalidDll;
    return std.mem.readInt(T, (try dll.loaded(rva, @sizeOf(T)))[0..@sizeOf(T)], .little);
}

fn string(dll: *const Dll, rva: u32) Error![]const u8 {
    const rest = try dll.loadedRest(rva);
    const end = std.mem.findScalar(u8, rest, 0) orelse return error.InvalidDll;
    return rest[0..end];
}
