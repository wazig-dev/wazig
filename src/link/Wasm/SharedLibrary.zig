//! A module with a `dylink.0` section, which a dynamic linker loads at run time. The output only
//! needs to know what it exports.
//! See https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md

const SharedLibrary = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = std.Build.Cache.Path;

const Wasm = @import("../Wasm.zig");
const Object = @import("Object.zig");

path: Path,
/// Whether its symbols are part of the symbol table yet.
is_linked: bool = false,
symbols: std.array_hash_map.Auto(Wasm.String, Symbol) = .empty,

pub const Symbol = union(enum) {
    function: Wasm.FunctionType.Index,
    data,
};

pub fn deinit(library: *SharedLibrary, gpa: Allocator) void {
    library.symbols.deinit(gpa);
    library.* = undefined;
}

pub fn parse(wasm: *Wasm, bytes: []const u8, path: Path) !SharedLibrary {
    const gpa = wasm.base.comp.gpa;
    if (!std.mem.startsWith(u8, bytes, &std.wasm.magic ++ &std.wasm.version)) return error.BadObjectMagic;

    var library: SharedLibrary = .{ .path = path };
    errdefer library.deinit(gpa);

    var func_types: std.ArrayList(Wasm.FunctionType.Index) = .empty;
    defer func_types.deinit(gpa);
    // Index into `func_types` for each function.
    var functions: std.ArrayList(u32) = .empty;
    defer functions.deinit(gpa);
    var imported_globals_len: u32 = 0;
    // Whether each global that the module defines is mutable.
    var globals: std.ArrayList(bool) = .empty;
    defer globals.deinit(gpa);

    var has_dylink = false;
    var pos: usize = 8;
    while (pos < bytes.len) {
        const section_tag, pos = try Object.readEnum(std.wasm.Section, bytes, pos);
        const len, pos = try Object.readCount(bytes, pos, bytes.len);
        const end = pos + len;
        switch (section_tag) {
            .custom => if (!has_dylink) {
                const name, _ = try Object.readName(bytes[0..end], pos);
                // It has to be the first section.
                if (!std.mem.eql(u8, name, "dylink.0")) return error.NoDylinkSection;
                has_dylink = true;
            },
            .type => {
                const count, pos = try Object.readCount(bytes, pos, end);
                for (try func_types.addManyAsSlice(gpa, count)) |*func_type| {
                    const form, pos = try Object.readByte(bytes, pos);
                    if (form != std.wasm.function_type) return error.ExpectedFuncType;
                    const params, pos = try Object.readName(bytes, pos);
                    const returns, pos = try Object.readName(bytes, pos);
                    func_type.* = try wasm.addFuncType(.{
                        .params = .fromString(try wasm.internString(params)),
                        .returns = .fromString(try wasm.internString(returns)),
                    });
                }
            },
            .import => {
                const count, pos = try Object.readCount(bytes, pos, end);
                for (0..count) |_| {
                    _, pos = try Object.readName(bytes, pos);
                    _, pos = try Object.readName(bytes, pos);
                    const kind, pos = try Object.readEnum(std.wasm.ExternalKind, bytes, pos);
                    switch (kind) {
                        .function => {
                            const type_index, pos = try Object.readLeb(u32, bytes, pos);
                            try functions.append(gpa, type_index);
                        },
                        .table => {
                            _, pos = try Object.readByte(bytes, pos);
                            pos = try skipLimits(bytes, pos);
                        },
                        .memory => {
                            const flags, _ = try Object.readByte(bytes, pos);
                            try Object.checkAddressSize(wasm, path, @bitCast(flags));
                            pos = try skipLimits(bytes, pos);
                        },
                        .global => {
                            _, pos = try Object.readByte(bytes, pos);
                            _, pos = try Object.readByte(bytes, pos);
                            imported_globals_len += 1;
                        },
                        .tag => {
                            _, pos = try Object.readByte(bytes, pos);
                            _, pos = try Object.readLeb(u32, bytes, pos);
                        },
                    }
                }
            },
            .function => {
                const count, pos = try Object.readCount(bytes, pos, end);
                for (try functions.addManyAsSlice(gpa, count)) |*type_index| {
                    type_index.*, pos = try Object.readLeb(u32, bytes, pos);
                }
            },
            .global => {
                const count, pos = try Object.readCount(bytes, pos, end);
                for (try globals.addManyAsSlice(gpa, count)) |*is_mutable| {
                    _, pos = try Object.readByte(bytes, pos);
                    const mutability, pos = try Object.readByte(bytes, pos);
                    is_mutable.* = mutability != 0;
                    pos = try skipExpr(bytes, pos);
                }
            },
            .@"export" => {
                const count, pos = try Object.readCount(bytes, pos, end);
                for (0..count) |_| {
                    const name, pos = try Object.readName(bytes, pos);
                    const kind, pos = try Object.readEnum(std.wasm.ExternalKind, bytes, pos);
                    const index, pos = try Object.readLeb(u32, bytes, pos);
                    if (isLocal(name)) continue;
                    const symbol: Symbol = switch (kind) {
                        .function => symbol: {
                            if (index >= functions.items.len) return error.MalformedObject;
                            const type_index = functions.items[index];
                            if (type_index >= func_types.items.len) return error.MalformedObject;
                            break :symbol .{ .function = func_types.items[type_index] };
                        },
                        .global => symbol: {
                            if (index < imported_globals_len) continue;
                            const defined_index = index - imported_globals_len;
                            if (defined_index >= globals.items.len) return error.MalformedObject;
                            // Only the address of a variable is constant.
                            if (globals.items[defined_index]) continue;
                            break :symbol .data;
                        },
                        .table, .memory, .tag => continue,
                    };
                    try library.symbols.put(gpa, try wasm.internString(name), symbol);
                }
            },
            else => {},
        }
        if (pos > end) return error.MalformedSection;
        pos = end;
    }
    if (!has_dylink) return error.NoDylinkSection;
    return library;
}

/// Whether the export is only for the dynamic linker. LLD has the same list.
fn isLocal(name: []const u8) bool {
    return std.mem.eql(u8, name, "__wasm_apply_data_relocs") or
        std.mem.eql(u8, name, "__wasm_call_ctors") or
        std.mem.startsWith(u8, name, "__start_") or
        std.mem.startsWith(u8, name, "__stop_");
}

/// The limits of a 64-bit memory or table can have more than 32 bits.
fn skipLimits(bytes: []const u8, start_pos: usize) !usize {
    const flags_byte, var pos = try Object.readByte(bytes, start_pos);
    const flags: std.wasm.Limits.Flags = @bitCast(flags_byte);
    _, pos = try Object.readLeb(u64, bytes, pos);
    if (flags.has_max) _, pos = try Object.readLeb(u64, bytes, pos);
    if (flags.has_page_size) _, pos = try Object.readLeb(u32, bytes, pos);
    return pos;
}

/// Object files only have one constant, but with `extended_const`, a module can add some.
fn skipExpr(bytes: []const u8, start_pos: usize) !usize {
    var pos = start_pos;
    while (true) {
        const opcode, const next_pos = try Object.readByte(bytes, pos);
        if (opcode == Object.ref_null) {
            _, pos = try Object.readLeb(i32, bytes, next_pos);
            continue;
        }
        pos = switch (std.enums.fromInt(std.wasm.Opcode, opcode) orelse return error.InvalidInitOpcode) {
            .end => return next_pos,
            .i32_add, .i32_sub, .i32_mul, .i64_add, .i64_sub, .i64_mul => next_pos,
            else => try Object.exprEndPos(bytes, pos),
        };
    }
}
