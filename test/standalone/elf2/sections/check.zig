//! Checks that `.debug_aranges` of a program only contains what the compiler has written, because readers
//! take unused space at its end for another table.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);

    const ehdr: *align(1) const std.elf.Elf64_Ehdr = @ptrCast(file);
    const shdrs = @as([*]align(1) const std.elf.Elf64_Shdr, @ptrCast(file[@intCast(ehdr.e_shoff)..]))[0..ehdr.e_shnum];
    const names = file[@intCast(shdrs[ehdr.e_shstrndx].sh_offset)..];
    const section = for (shdrs) |shdr| {
        if (std.mem.eql(u8, std.mem.sliceTo(names[shdr.sh_name..], 0), ".debug_aranges"))
            break file[@intCast(shdr.sh_offset)..][0..@intCast(shdr.sh_size)];
    } else return error.MissingSection;

    var offset: usize = 0;
    while (offset < section.len) {
        const length = std.mem.readInt(u32, section[offset..][0..4], .little);
        const version = std.mem.readInt(u16, section[offset + 4 ..][0..2], .little);
        if (length == 0 or version != 2) return error.InvalidTable;
        offset += 4 + length;
    }
    if (offset == 0 or offset != section.len) return error.InvalidSize;
}
