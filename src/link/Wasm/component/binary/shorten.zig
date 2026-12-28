//! Writes the numbers in the code of a module in their shortest form.
//!
//! Object files leave 5 or 10 bytes for each number that the linker fills in, although most need
//! only one to three. Without this padding, programs are about 5% smaller.

const std = @import("std");
const instr = @import("instr.zig");
const leb128 = @import("../leb128.zig");

const code_section = 10;

/// Rewrites the module in place, because it only gets smaller, and returns its new length. Code
/// that this does not understand stays as it is.
///
/// This moves code, so the module must not have debug information.
pub fn shortenNumbers(module: []u8) usize {
    const section = findMovableCode(module) orelse return module.len;
    var read = section.first_function;
    var write = read;
    while (read < section.end) {
        const size = readU32(module, &read) orelse unreachable; // `findMovableCode` has checked it.
        const function = module[read..][0..size];
        const new_size = shortenFunction(function);
        // The new size does not take more space than the old one, so this does not reach `function`.
        write += leb128.writeU32Leb128(module[write..], @intCast(new_size));
        @memmove(module[write..][0..new_size], function[0..new_size]);
        write += new_size;
        read += size;
    }
    std.leb.writeUnsignedExtended(
        module[section.size_start..section.size_end],
        @as(u32, @intCast(write - section.size_end)),
    );
    const rest = module[section.end..];
    @memmove(module[write..][0..rest.len], rest);
    return write + rest.len;
}

/// Whether a custom section of this name has offsets in the code.
pub fn refersToCode(name: []const u8) bool {
    for ([_][]const u8{
        ".debug_", "external_debug_info", "metadata.code.", "reloc.", "sourceMappingURL",
    }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

const CodeSection = struct {
    size_start: usize,
    size_end: usize,
    first_function: usize,
    end: usize,
};

/// Returns null if the module has no code, is malformed, or has other sections that refer to the code.
fn findMovableCode(module: []const u8) ?CodeSection {
    return findCodeSection(module, true);
}

/// Returns null if the module has no code or is malformed.
pub fn findCode(module: []const u8) ?CodeSection {
    return findCodeSection(module, false);
}

fn findCodeSection(module: []const u8, must_be_movable: bool) ?CodeSection {
    var found: ?CodeSection = null;
    var pos: usize = 8;
    while (pos < module.len) {
        const id = module[pos];
        pos += 1;
        const size_start = pos;
        const size = readU32(module, &pos) orelse return null;
        const contents = pos;
        if (size > module.len - contents) return null;
        const end = contents + size;
        if (id == 0) {
            const name_len = readU32(module[0..end], &pos) orelse return null;
            if (name_len > end - pos) return null;
            if (must_be_movable and refersToCode(module[pos..][0..name_len])) return null;
        } else if (id == code_section) {
            var functions = readU32(module[0..end], &pos) orelse return null;
            found = .{ .size_start = size_start, .size_end = contents, .first_function = pos, .end = end };
            while (functions > 0) : (functions -= 1) {
                const function_size = readU32(module[0..end], &pos) orelse return null;
                if (function_size > end - pos) return null;
                pos += function_size;
            }
            if (pos != end) return null;
        }
        pos = end;
    }
    return found;
}

fn readU32(bytes: []const u8, pos: *usize) ?u32 {
    const number = leb128.readU32Leb128(bytes[pos.*..]) catch return null;
    pos.* += number.bytes_read;
    return number.value;
}

/// `function` has the locals and the instructions. Returns the new length.
pub fn shortenFunction(function: []u8) usize {
    const locals_end = skipLocals(function) orelse return function.len;
    var c: Copy = .{ .bytes = function };
    c.number(.unsigned);
    while (c.read < locals_end) {
        c.number(.unsigned);
        c.valueType();
    }
    c.instructions();
    return c.write;
}

/// The same for code without locals.
pub fn shortenCode(code: []u8) usize {
    var c: Copy = .{ .bytes = code };
    c.instructions();
    return c.write;
}

fn skipLocals(function: []const u8) ?usize {
    var pos: usize = 0;
    var runs = readU32(function, &pos) orelse return null;
    while (runs > 0) : (runs -= 1) {
        _ = readU32(function, &pos) orelse return null;
        if (pos == function.len) return null;
        if (function[pos] == 0x63 or function[pos] == 0x64) pos += 1; // See `valueType`.
        const value_type = leb128.readS33Leb128(function[pos..]) catch return null;
        pos += value_type.bytes_read;
    }
    return pos;
}

/// Copies the parts of a function towards its start.
const Copy = struct {
    bytes: []u8,
    read: usize = 0,
    write: usize = 0,

    fn raw(c: *Copy, len: usize) void {
        @memmove(c.bytes[c.write..][0..len], c.bytes[c.read..][0..len]);
        c.read += len;
        c.write += len;
    }

    fn byte(c: *Copy) void {
        c.bytes[c.write] = c.bytes[c.read];
        c.read += 1;
        c.write += 1;
    }

    fn number(c: *Copy, signedness: std.lang.Signedness) void {
        const start = c.write;
        while (c.bytes[c.read] & 0x80 != 0) c.byte();
        c.byte();
        c.write = start + leb128.removePadding(c.bytes[start..c.write], signedness);
    }

    /// Reads an unsigned number and copies it.
    fn count(c: *Copy) u32 {
        const result = leb128.readU32Leb128(c.bytes[c.read..]) catch unreachable;
        c.number(.unsigned);
        return result.value;
    }

    /// Also the type of a block: that is a value type, nothing, or the number of a function type.
    fn valueType(c: *Copy) void {
        switch (c.bytes[c.read]) {
            0x63, 0x64 => { // (ref null $t) and (ref $t)
                c.byte();
                c.number(.signed);
            },
            else => c.number(.signed),
        }
    }

    fn instructions(c: *Copy) void {
        while (c.read < c.bytes.len) {
            var end = c.read;
            const instruction = instr.decode(c.bytes, &end) catch break;
            instr.skipImmediates(instruction.shape, c.bytes, &end) catch break;
            c.byte();
            if (instruction.prefix != 0) c.number(.unsigned);
            c.immediates(instruction.shape);
            std.debug.assert(c.read == end);
        }
        c.raw(c.bytes.len - c.read);
    }

    fn immediates(c: *Copy, shape: instr.Imm) void {
        switch (shape) {
            .none => {},
            .block_type => c.valueType(),
            .index => c.number(.unsigned),
            .index_pair, .index_pair_swapped, .call_indirect => {
                c.number(.unsigned);
                c.number(.unsigned);
            },
            .br_table => {
                for (0..c.count()) |_| c.number(.unsigned);
                c.number(.unsigned);
            },
            .mem_arg, .mem_arg_lane => {
                const has_memory = c.count() & 0x40 != 0;
                if (has_memory) c.number(.unsigned);
                c.number(.unsigned);
                if (shape == .mem_arg_lane) c.byte();
            },
            .lane, .reserved_byte => c.byte(),
            .shuffle, .v128 => c.raw(16),
            .s32, .s64, .heap_type, .ref_type, .ref_null_type => c.number(.signed),
            .f32 => c.raw(4),
            .f64 => c.raw(8),
            .cast_branch => {
                c.byte();
                c.number(.unsigned);
                c.number(.signed);
                c.number(.signed);
            },
            .select_types => for (0..c.count()) |_| c.valueType(),
            .try_table => {
                c.valueType();
                for (0..c.count()) |_| {
                    const has_tag = c.bytes[c.read] < 2;
                    c.byte();
                    if (has_tag) c.number(.unsigned);
                    c.number(.unsigned);
                }
            },
            .resume_table, .resume_throw_table => {
                c.number(.unsigned);
                if (shape == .resume_throw_table) c.number(.unsigned);
                for (0..c.count()) |_| {
                    const has_label = c.bytes[c.read] == 0;
                    c.byte();
                    c.number(.unsigned);
                    if (has_label) c.number(.unsigned);
                }
            },
        }
    }
};

const testing = std.testing;

fn testShorten(input: []const u8, expected: []const u8) !void {
    const start = "\x00asm\x01\x00\x00\x00" ++ "\x05\x03\x01\x00\x01"; // a memory section
    const end = "\x00\x04\x03abc"; // a custom section
    var buffer: [512]u8 = undefined;
    const module = try std.mem.print(&buffer, start ++ "\x0a{c}\x02\x02\x00\x0b{c}{s}" ++ end, .{
        @as(u8, @intCast(input.len + 5)), @as(u8, @intCast(input.len)), input,
    });
    var expected_buffer: [512]u8 = undefined;
    const expected_module = try std.mem.print(&expected_buffer, start ++ "\x0a{c}\x02\x02\x00\x0b{c}{s}" ++ end, .{
        @as(u8, @intCast(expected.len + 5)), @as(u8, @intCast(expected.len)), expected,
    });
    try testing.expectEqualSlices(u8, expected_module, module[0..shortenNumbers(module)]);
}

test "shortenNumbers: numbers of all kinds" {
    try testShorten(
        "\x01\x82\x80\x00\x7f" ++ // two locals of type i32
            "\x10\x81\x80\x80\x80\x00" ++ // call 1
            "\x41\x80\x88\x80\x80\x00\x1a" ++ // i32.const 1024
            "\x41\xff\xff\xff\xff\x7f\x1a" ++ // i32.const -1
            "\x41\x80\x80\x80\x80\x78\x1a" ++ // i32.const 0x80000000
            "\x42\xc0\x80\x80\x80\x80\x80\x80\x80\x80\x00\x1a" ++ // i64.const 64
            "\x41\x00\x28\x02\x84\x80\x80\x80\x00\x1a" ++ // i32.load offset=4
            "\x41\x00\x11\x85\x80\x80\x80\x00\x80\x80\x80\x80\x00\x1a" ++ // call_indirect (type 5)
            "\x44\x80\x00\x80\x00\x80\x00\x80\x00\x1a" ++ // f64.const, which is no number of this kind
            "\xfd\x0c\x80\x00\x80\x00\x80\x00\x80\x00\x80\x00\x80\x00\x80\x00\x80\x00\x1a" ++ // v128.const
            "\x0b",
        "\x01\x02\x7f" ++
            "\x10\x01" ++
            "\x41\x80\x08\x1a" ++
            "\x41\x7f\x1a" ++
            "\x41\x80\x80\x80\x80\x78\x1a" ++
            "\x42\xc0\x00\x1a" ++
            "\x41\x00\x28\x02\x04\x1a" ++
            "\x41\x00\x11\x05\x00\x1a" ++
            "\x44\x80\x00\x80\x00\x80\x00\x80\x00\x1a" ++
            "\xfd\x0c\x80\x00\x80\x00\x80\x00\x80\x00\x80\x00\x80\x00\x80\x00\x80\x00\x1a" ++
            "\x0b",
    );
}

test "shortenNumbers: the type of a block is a signed number" {
    // 5 fits into one byte. 64 does not, because 0x40 is a block without a type.
    try testShorten(
        "\x00\x02\x85\x80\x80\x80\x00\x0b\x02\xc0\x80\x80\x80\x00\x0b\x02\x40\x0b\x0b",
        "\x00\x02\x05\x0b\x02\xc0\x00\x0b\x02\x40\x0b\x0b",
    );
    // try_table (type 64) with a tag and a label
    try testShorten(
        "\x00\x1f\xc0\x80\x80\x80\x00\x01\x01\x81\x80\x80\x80\x00\x00\x0b\x0b",
        "\x00\x1f\xc0\x00\x01\x01\x01\x00\x0b\x0b",
    );
}

test "shortenNumbers: unknown code and offsets in the code" {
    // 0xfe 0x04 is `pause` of a proposal, which is not a load with an address.
    try testShorten(
        "\x00\xfe\x04\x43\x80\x00\x00\x00\x1a\x0b",
        "\x00\xfe\x04\x43\x80\x00\x00\x00\x1a\x0b",
    );
    // 0x06 is `try` of the old exceptions. What follows stays as it is.
    try testShorten(
        "\x00\x10\x81\x80\x80\x80\x00\x06\x40\x10\x81\x80\x80\x80\x00\x0b\x0b",
        "\x00\x10\x01\x06\x40\x10\x81\x80\x80\x80\x00\x0b\x0b",
    );
    const with_hints = "\x00asm\x01\x00\x00\x00" ++ "\x00\x0e\x0dmetadata.code" ++
        "\x0a\x0a\x01\x08\x00\x10\x81\x80\x80\x80\x00\x0b";
    var module = with_hints.*;
    try testing.expectEqual(with_hints.len - 4, shortenNumbers(&module));
    var hints = ("\x00asm\x01\x00\x00\x00" ++ "\x00\x0f\x0emetadata.code." ++
        "\x0a\x0a\x01\x08\x00\x10\x81\x80\x80\x80\x00\x0b").*;
    try testing.expectEqual(hints.len, shortenNumbers(&hints));
}
