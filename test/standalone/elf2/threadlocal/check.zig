//! Checks the offset from the thread pointer in the code of `address`. On LoongArch, the thread pointer is the
//! start of the TLS block.

const std = @import("std");
const elf = std.elf;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);

    const variable = try findSymbol(file, "variable");
    const address = try findSymbol(file, "address");

    // `lu12i.w` for the high bits, `add.d` with the thread pointer, and `addi.d` for the low bits
    const code = std.mem.bytesAsSlice(u32, address.contents);
    const high_index = for (code, 0..) |instruction, i| {
        if (instruction >> 25 == 0b0001010) break i;
    } else return error.MissingInstruction;
    const low = for (code[high_index..]) |instruction| {
        if (instruction >> 22 == 0b0000001011) break instruction;
    } else return error.MissingInstruction;
    const offset = (@as(i64, signExtend(i20, code[high_index] >> 5)) << 12) + signExtend(i12, low >> 10);

    const expected = variable.value + 0x900;
    // Otherwise, the high bits do not depend on the sign of the low bits.
    if (expected & 0x800 == 0) return error.UnexpectedPlace;
    if (offset != expected) {
        std.debug.print("expected 0x{x}, found 0x{x}\n", .{ expected, offset });
        return error.UnexpectedOffset;
    }
}

const Symbol = struct {
    value: u64,
    contents: []const u8,
};

fn findSymbol(file: []const u8, name: []const u8) !Symbol {
    const ehdr: *align(1) const elf.Elf64_Ehdr = @ptrCast(file);
    const shdrs = @as([*]align(1) const elf.Elf64_Shdr, @ptrCast(file[@intCast(ehdr.e_shoff)..]))[0..ehdr.e_shnum];
    for (shdrs) |symtab| {
        if (symtab.sh_type != elf.SHT_SYMTAB) continue;
        const names = file[@intCast(shdrs[symtab.sh_link].sh_offset)..];
        for (std.mem.bytesAsSlice(elf.Elf64_Sym, file[@intCast(symtab.sh_offset)..][0..@intCast(symtab.sh_size)])) |sym| {
            if (!std.mem.eql(u8, std.mem.sliceTo(names[sym.st_name..], 0), name)) continue;
            const section = &shdrs[sym.st_shndx];
            return .{
                .value = sym.st_value,
                // The value of a thread-local variable is not an address.
                .contents = if (sym.st_type() == elf.STT_TLS)
                    &.{}
                else
                    file[@intCast(section.sh_offset + sym.st_value - section.sh_addr)..][0..@intCast(sym.st_size)],
            };
        }
    }
    return error.MissingSymbol;
}

fn signExtend(comptime T: type, bits: u32) T {
    return @bitCast(@as(@Int(.unsigned, @bitSizeOf(T)), @truncate(bits)));
}
