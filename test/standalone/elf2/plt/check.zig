//! Checks the procedure linkage table of a dynamic program. Without lazy binding, or without the right CPU,
//! running the program would not find all mistakes.

const std = @import("std");

const Section = struct {
    address: u64,
    contents: []const u8,

    fn int(section: *const Section, comptime T: type, offset: u64) T {
        return std.mem.readInt(T, section.contents[@intCast(offset)..][0..@sizeOf(T)], .little);
    }
};

const Layout = struct {
    header_size: u64,
    entry_size: u64,
    got_header_entries: u64,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);

    const ehdr: *align(1) const std.elf.Elf64_Ehdr = @ptrCast(file);
    const plt = try findSection(file, ".plt");
    const got_plt = try findSection(file, ".got.plt");
    const rela_plt = try findSection(file, ".rela.plt");
    const layout: Layout = switch (ehdr.e_machine) {
        .X86_64 => .{ .header_size = 16, .entry_size = 16, .got_header_entries = 3 },
        .LOONGARCH => .{ .header_size = 32, .entry_size = 16, .got_header_entries = 2 },
        else => return error.UnexpectedMachine,
    };

    const relocations_len = @divExact(rela_plt.contents.len, @sizeOf(std.elf.Elf64_Rela));
    if (relocations_len < 5) return error.NotEnoughEntries;
    try expectEqual(layout.header_size + relocations_len * layout.entry_size, plt.contents.len);
    try expectEqual((layout.got_header_entries + relocations_len) * 8, got_plt.contents.len);

    switch (ehdr.e_machine) {
        .X86_64 => try expectEqual(got_plt.address + 8, plt.address + 6 +% signExtend(i32, plt.int(u32, 2))),
        .LOONGARCH => {
            try expectEqual(got_plt.address, loongarchAddress(&plt, 0, 8));
            try expectEqual(got_plt.address, loongarchAddress(&plt, 0, 16));
            try expectEqual(0x4c0001e0, plt.int(u32, 28)); // jr $t3
        },
        else => unreachable,
    }

    for (0..relocations_len) |i| {
        const entry_offset = layout.header_size + i * layout.entry_size;
        const got_offset = (layout.got_header_entries + i) * 8;
        // Otherwise, nothing uses the entry.
        if (rela_plt.int(u64, i * @sizeOf(std.elf.Elf64_Rela) + 8) != 0)
            try expectEqual(got_plt.address + got_offset, rela_plt.int(u64, i * @sizeOf(std.elf.Elf64_Rela)));

        switch (ehdr.e_machine) {
            .X86_64 => {
                const plt_sec = try findSection(file, ".plt.sec");
                try expectEqual(i, plt.int(u32, entry_offset + 5));
                try expectEqual(plt.address, plt.address + entry_offset + 14 +% signExtend(i32, plt.int(u32, entry_offset + 10)));
                try expectEqual(
                    got_plt.address + got_offset,
                    plt_sec.address + i * 16 + 10 +% signExtend(i32, plt_sec.int(u32, i * 16 + 6)),
                );
                try expectEqual(plt.address + entry_offset, got_plt.int(u64, got_offset));
            },
            .LOONGARCH => {
                try expectEqual(got_plt.address + got_offset, loongarchAddress(&plt, entry_offset, entry_offset + 4));
                try expectEqual(0x4c0001ed, plt.int(u32, entry_offset + 8)); // jirl $t1, $t3, 0
                try expectEqual(plt.address, got_plt.int(u64, got_offset));
            },
            else => unreachable,
        }
    }
}

fn findSection(file: []const u8, name: []const u8) !Section {
    const ehdr: *align(1) const std.elf.Elf64_Ehdr = @ptrCast(file);
    const shdrs = @as([*]align(1) const std.elf.Elf64_Shdr, @ptrCast(file[@intCast(ehdr.e_shoff)..]))[0..ehdr.e_shnum];
    const names = file[@intCast(shdrs[ehdr.e_shstrndx].sh_offset)..];
    for (shdrs) |shdr| {
        if (std.mem.eql(u8, std.mem.sliceTo(names[shdr.sh_name..], 0), name)) return .{
            .address = shdr.sh_addr,
            .contents = file[@intCast(shdr.sh_offset)..][0..@intCast(shdr.sh_size)],
        };
    }
    return error.MissingSection;
}

/// The address that `pcalau12i` at `high_offset` and the 12 bits in the instruction at `low_offset` make.
fn loongarchAddress(plt: *const Section, high_offset: u64, low_offset: u64) u64 {
    const high = plt.int(u32, high_offset);
    std.debug.assert(high >> 25 == 0b0001101);
    const page = ((plt.address + high_offset) & ~@as(u64, 0xfff)) +% (signExtend(i20, high >> 5) << 12);
    return page +% signExtend(i12, plt.int(u32, low_offset) >> 10);
}

fn signExtend(comptime T: type, bits: u32) u64 {
    return @bitCast(@as(i64, @as(T, @bitCast(@as(@Int(.unsigned, @bitSizeOf(T)), @truncate(bits))))));
}

fn expectEqual(expected: u64, actual: u64) !void {
    if (expected != actual) {
        std.debug.print("expected 0x{x}, found 0x{x}\n", .{ expected, actual });
        return error.UnexpectedValue;
    }
}
