//! Synthesize the wasi-preview1 adapter splicer's "fixup" core
//! module.
//!
//! The fixup is instantiated *last* inside the wrapping component
//! (after main + adapter). Its job is to write the adapter's
//! preview1 exports into the shim's funcref table so that calls
//! through the shim trampolines reach real adapter funcs instead of
//! trapping. We use an *active* element segment that initialises
//! the imported table with the imported funcs at offset 0 — this
//! runs implicitly during instantiation and avoids the need for a
//! start function (matching `wit-component`'s emitter exactly).
//!
//! Wire shape:
//!
//!   ┌─ fixup core module ─────────────────────────────────────────┐
//!   │ types: one (func ...) per UNIQUE preview1-import signature  │
//!   │   (matches the shim's type list, in the same order)         │
//!   │ imports:                                                    │
//!   │   "" "0" func sig0                  (adapter export 0)      │
//!   │   "" "1" func sig1                  (adapter export 1)      │
//!   │   …                                                         │
//!   │   "" "\$imports" table funcref      (the shim's table)      │
//!   │ elem 0: active (table 0, offset i32.const 0)                │
//!   │   funcs: [0, 1, 2, …, N-1]                                  │
//!   └─────────────────────────────────────────────────────────────┘
//!
//! Slot order matches `shim.zig`'s slot order — same i'th index
//! everywhere.
//!
//! In a program with the threads of WASI 0.3, other threads can run
//! while a function waits. They change `__stack_pointer` and
//! `__tls_base` of the main module. For a slot with `waits`, the fixup
//! has a wrapper that restores both, and writes that into the table.
//! The values are on the WebAssembly stack during the call, because
//! each thread has its own one.

const std = @import("std");
const Allocator = std.mem.Allocator;

const wtypes = @import("../core_types.zig");
const leb = @import("../leb128.zig");
const Slot = @import("shim.zig").Slot;

pub const Error = error{OutOfMemory};

/// The globals of the main module that belong to the running thread. The fixup imports them by these names.
pub const ThreadGlobals = struct {
    stack_pointer: bool = false,
    tls_base: bool = false,
    is_64: bool = false,

    pub const stack_pointer_name = "__stack_pointer";
    pub const tls_base_name = "__tls_base";

    fn count(globals: ThreadGlobals) u32 {
        return @as(u32, @intFromBool(globals.stack_pointer)) + @intFromBool(globals.tls_base);
    }
};

/// Build the fixup core wasm bytes.
///
/// The slots must match the shim's slots — same length, same order,
/// same signatures — because the fixup pairs imported adapter func
/// i with shim table slot i.
pub fn build(gpa: Allocator, slots: []const Slot, globals: ThreadGlobals) Error![]u8 {
    const has_globals = globals.count() != 0;
    var wrapper_count: u32 = 0;
    for (slots) |slot| wrapper_count += @intFromBool(slot.waits and has_globals);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    var sig_idx_for_slot = try gpa.alloc(u32, slots.len);
    defer gpa.free(sig_idx_for_slot);

    var unique_sigs = std.ArrayList(Slot).empty;
    defer unique_sigs.deinit(gpa);

    for (slots, 0..) |s, i| {
        var found: ?u32 = null;
        for (unique_sigs.items, 0..) |u, j| {
            if (sigEql(u, s)) {
                found = @intCast(j);
                break;
            }
        }
        if (found) |idx| {
            sig_idx_for_slot[i] = idx;
        } else {
            sig_idx_for_slot[i] = @intCast(unique_sigs.items.len);
            try unique_sigs.append(gpa, s);
        }
    }

    // type section
    {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(gpa);
        // The last one is for the start function.
        const has_start = wrapper_count != 0 and globals.tls_base;
        try writeU32Leb(gpa, &body, @intCast(unique_sigs.items.len + @intFromBool(has_start)));
        for (unique_sigs.items) |s| {
            try body.append(gpa, 0x60);
            try writeU32Leb(gpa, &body, @intCast(s.params.len));
            for (s.params) |p| try body.append(gpa, valTypeByte(p));
            try writeU32Leb(gpa, &body, @intCast(s.results.len));
            for (s.results) |r| try body.append(gpa, valTypeByte(r));
        }
        if (has_start) try body.appendSlice(gpa, &.{ 0x60, 0, 0 });
        try writeSection(gpa, &out, 0x01, body.items);
    }

    // import section: N funcs, then the table (matching wit-
    // component's order so func indexspace is 0..N-1 for the
    // imported adapter funcs), then the globals.
    {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(gpa);
        try writeU32Leb(gpa, &body, @intCast(slots.len + 1 + if (wrapper_count != 0) globals.count() else 0));

        var name_buf: [16]u8 = undefined;
        for (sig_idx_for_slot, 0..) |t, i| {
            try writeU32Leb(gpa, &body, 0);
            const name = std.fmt.bufPrint(&name_buf, "{d}", .{i}) catch unreachable;
            try writeU32Leb(gpa, &body, @intCast(name.len));
            try body.appendSlice(gpa, name);
            try body.append(gpa, 0x00); // import desc: func
            try writeU32Leb(gpa, &body, t);
        }

        try writeU32Leb(gpa, &body, 0); // module ""
        const tbl_field = "$imports";
        try writeU32Leb(gpa, &body, @intCast(tbl_field.len));
        try body.appendSlice(gpa, tbl_field);
        try body.append(gpa, 0x01); // import desc: table
        try body.append(gpa, 0x70); // funcref
        try body.append(gpa, 0x01); // min/max present
        try writeU32Leb(gpa, &body, @intCast(slots.len));
        try writeU32Leb(gpa, &body, @intCast(slots.len));

        if (wrapper_count != 0) for ([_]bool{ globals.stack_pointer, globals.tls_base }, [_][]const u8{
            ThreadGlobals.stack_pointer_name, ThreadGlobals.tls_base_name,
        }) |exists, name| {
            if (!exists) continue;
            try writeU32Leb(gpa, &body, 0); // module ""
            try writeU32Leb(gpa, &body, @intCast(name.len));
            try body.appendSlice(gpa, name);
            try body.append(gpa, 0x03); // import desc: global
            try body.append(gpa, valTypeByte(if (globals.is_64) .i64 else .i32));
            try body.append(gpa, 0x01); // mutable
        };

        try writeSection(gpa, &out, 0x02, body.items);
    }

    const wrappers: Wrappers = .{ .globals = globals, .first = @intCast(slots.len), .count = wrapper_count };
    if (wrapper_count != 0) try wrappers.writeDeclarations(gpa, &out, slots, sig_idx_for_slot, @intCast(unique_sigs.items.len));

    // element section: one active elem segment that initialises
    // table 0 starting at offset 0 with funcs 0..N-1.
    if (slots.len > 0) {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(gpa);
        try body.append(gpa, 0x01); // 1 segment
        // flags = 0: active, table 0, funcref via funcidx
        try body.append(gpa, 0x00);
        // offset: i32.const 0; end
        try body.append(gpa, 0x41);
        try writeS32Leb(gpa, &body, 0);
        try body.append(gpa, 0x0b);
        // funcidx vector
        try writeU32Leb(gpa, &body, @intCast(slots.len));
        var wrapper = wrappers.first;
        for (slots, 0..) |slot, i| {
            const is_wrapped = slot.waits and has_globals;
            try writeU32Leb(gpa, &body, if (is_wrapped) wrapper else @intCast(i));
            wrapper += @intFromBool(is_wrapped);
        }
        try writeSection(gpa, &out, 0x09, body.items);
    }

    if (wrapper_count != 0) try wrappers.writeCode(gpa, &out, slots);
    return out.toOwnedSlice(gpa);
}

/// The functions that the fixup defines: one for each slot with `waits`, in the same order, and then the start function.
const Wrappers = struct {
    globals: ThreadGlobals,
    first: u32,
    count: u32,

    fn stackPointer(wrappers: Wrappers) ?u32 {
        return if (wrappers.globals.stack_pointer) 0 else null;
    }

    fn tlsBase(wrappers: Wrappers) ?u32 {
        return if (wrappers.globals.tls_base) @intFromBool(wrappers.globals.stack_pointer) else null;
    }

    /// `__tls_base` of the main thread, for the time while a thread waits. The host can call `cabi_realloc` then, and
    /// that must not use the variables of the thread that ran last. It also uses those of the main thread for the result
    /// of the call itself, because nothing tells it which thread has called.
    /// This is a global of the fixup, because the initial value of a global can't come from a mutable one. The start
    /// function sets it before the program has any other thread.
    fn mainTlsBase(wrappers: Wrappers) u32 {
        return wrappers.globals.count();
    }

    /// The sections between the imports and the code, except for the elements.
    fn writeDeclarations(
        wrappers: Wrappers,
        gpa: Allocator,
        out: *std.ArrayList(u8),
        slots: []const Slot,
        sig_idx_for_slot: []const u32,
        start_sig_idx: u32,
    ) Error!void {
        var functions: std.ArrayList(u8) = .empty;
        defer functions.deinit(gpa);
        const has_start = wrappers.globals.tls_base;
        try writeU32Leb(gpa, &functions, wrappers.count + @intFromBool(has_start));
        for (slots, sig_idx_for_slot) |slot, sig_idx| {
            if (slot.waits) try writeU32Leb(gpa, &functions, sig_idx);
        }
        if (has_start) try writeU32Leb(gpa, &functions, start_sig_idx);
        try writeSection(gpa, out, 0x03, functions.items);
        if (!has_start) return;

        const val_type = valTypeByte(if (wrappers.globals.is_64) .i64 else .i32);
        const zero: u8 = if (wrappers.globals.is_64) 0x42 else 0x41;
        try writeSection(gpa, out, 0x06, &.{ 1, val_type, 0x01, zero, 0, 0x0b });

        var start: std.ArrayList(u8) = .empty;
        defer start.deinit(gpa);
        try writeU32Leb(gpa, &start, wrappers.first + wrappers.count);
        try writeSection(gpa, out, 0x08, start.items);
    }

    fn writeCode(wrappers: Wrappers, gpa: Allocator, out: *std.ArrayList(u8), slots: []const Slot) Error!void {
        const global_get = 0x23;
        const global_set = 0x24;
        const local_get = 0x20;
        const local_set = 0x21;

        var section: std.ArrayList(u8) = .empty;
        defer section.deinit(gpa);
        try writeU32Leb(gpa, &section, wrappers.count + @intFromBool(wrappers.globals.tls_base));

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        for (slots, 0..) |slot, slot_idx| {
            if (!slot.waits) continue;
            body.clearRetainingCapacity();
            try writeU32Leb(gpa, &body, @intCast(slot.results.len));
            for (slot.results) |result| try body.appendSlice(gpa, &.{ 1, valTypeByte(result) });

            if (wrappers.stackPointer()) |global| try instruction(gpa, &body, global_get, global);
            if (wrappers.tlsBase()) |global| {
                try instruction(gpa, &body, global_get, global);
                try instruction(gpa, &body, global_get, wrappers.mainTlsBase());
                try instruction(gpa, &body, global_set, global);
            }
            for (0..slot.params.len) |param| try instruction(gpa, &body, local_get, @intCast(param));
            try instruction(gpa, &body, 0x10, @intCast(slot_idx)); // call
            const first_result = slot.params.len;
            for (0..slot.results.len) |i| {
                try instruction(gpa, &body, local_set, @intCast(first_result + slot.results.len - 1 - i));
            }
            if (wrappers.tlsBase()) |global| try instruction(gpa, &body, global_set, global);
            if (wrappers.stackPointer()) |global| try instruction(gpa, &body, global_set, global);
            for (0..slot.results.len) |i| try instruction(gpa, &body, local_get, @intCast(first_result + i));
            try body.append(gpa, 0x0b);

            try writeU32Leb(gpa, &section, @intCast(body.items.len));
            try section.appendSlice(gpa, body.items);
        }
        if (wrappers.tlsBase()) |global| {
            body.clearRetainingCapacity();
            try body.append(gpa, 0); // no locals
            try instruction(gpa, &body, global_get, global);
            try instruction(gpa, &body, global_set, wrappers.mainTlsBase());
            try body.append(gpa, 0x0b);
            try writeU32Leb(gpa, &section, @intCast(body.items.len));
            try section.appendSlice(gpa, body.items);
        }
        try writeSection(gpa, out, 0x0a, section.items);
    }

    fn instruction(gpa: Allocator, body: *std.ArrayList(u8), opcode: u8, index: u32) Error!void {
        try body.append(gpa, opcode);
        try writeU32Leb(gpa, body, index);
    }
};

// ── helpers (mirrored from shim.zig — kept private here to avoid
// growing a shared util surface for two-call use) ──────────────────────────

fn sigEql(a: Slot, b: Slot) bool {
    return std.mem.eql(wtypes.ValType, a.params, b.params) and
        std.mem.eql(wtypes.ValType, a.results, b.results);
}

fn valTypeByte(v: wtypes.ValType) u8 {
    return switch (v) {
        .i32 => 0x7f,
        .i64 => 0x7e,
        .f32 => 0x7d,
        .f64 => 0x7c,
        .v128 => 0x7b,
        .funcref => 0x70,
        .externref => 0x6f,
        else => 0x7f,
    };
}

fn writeU32Leb(gpa: Allocator, buf: *std.ArrayList(u8), v: u32) Error!void {
    var tmp: [leb.max_u32_bytes]u8 = undefined;
    const n = leb.writeU32Leb128(&tmp, v);
    try buf.appendSlice(gpa, tmp[0..n]);
}

fn writeS32Leb(gpa: Allocator, buf: *std.ArrayList(u8), v: i32) Error!void {
    var tmp: [leb.max_s32_bytes]u8 = undefined;
    const n = leb.writeS32Leb128(&tmp, v);
    try buf.appendSlice(gpa, tmp[0..n]);
}

fn writeSection(gpa: Allocator, out: *std.ArrayList(u8), id: u8, body: []const u8) Error!void {
    try out.append(gpa, id);
    var len_buf: [leb.max_u32_bytes]u8 = undefined;
    const n = leb.writeU32Leb128(&len_buf, @intCast(body.len));
    try out.appendSlice(gpa, len_buf[0..n]);
    try out.appendSlice(gpa, body);
}

// ── tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;
const reader = @import("../binary/reader.zig");

test "build: empty slot list still produces a valid module" {
    const bytes = try build(testing.allocator, &.{}, .{});
    defer testing.allocator.free(bytes);

    var module = try reader.readModule(testing.allocator, bytes);
    defer module.deinit();

    // Only the table import (no funcs, no element segment).
    try testing.expectEqual(@as(usize, 1), module.imports.items.len);
    try testing.expectEqual(wtypes.ExternalKind.table, module.imports.items[0].kind);
    try testing.expectEqualStrings("$imports", module.imports.items[0].field_name);
    try testing.expectEqual(@as(usize, 0), module.elem_segments.items.len);
}

test "build: one i32->i32 slot — N funcs + table imports + active elem" {
    const i32_p = [_]wtypes.ValType{.i32};
    const i32_r = [_]wtypes.ValType{.i32};
    const slots = [_]Slot{
        .{ .params = &i32_p, .results = &i32_r },
    };
    const bytes = try build(testing.allocator, &slots, .{});
    defer testing.allocator.free(bytes);

    var module = try reader.readModule(testing.allocator, bytes);
    defer module.deinit();

    // N func imports + 1 table import.
    try testing.expectEqual(@as(usize, 2), module.imports.items.len);
    try testing.expectEqual(wtypes.ExternalKind.func, module.imports.items[0].kind);
    try testing.expectEqualStrings("0", module.imports.items[0].field_name);
    try testing.expectEqual(wtypes.ExternalKind.table, module.imports.items[1].kind);
    try testing.expectEqualStrings("$imports", module.imports.items[1].field_name);

    try testing.expectEqual(@as(usize, 1), module.funcs.items.len); // imported only
    try testing.expectEqual(@as(usize, 1), module.elem_segments.items.len);
    // No start function — the active elem runs at instantiation time.
    try testing.expect(module.start_var == null);
}

test "build: a slot that waits gets a wrapper" {
    const slots = [_]Slot{
        .{ .params = &.{}, .results = &.{.i32} },
        .{ .params = &.{ .i32, .i64 }, .results = &.{.i32}, .waits = true },
        .{ .params = &.{.i32}, .results = &.{} },
        .{ .params = &.{}, .results = &.{}, .waits = true },
    };

    // Without the globals, for example in a program without threads, there is nothing to restore.
    for ([_]ThreadGlobals{ .{}, .{ .is_64 = true } }) |globals| {
        const without = try build(testing.allocator, &slots, globals);
        defer testing.allocator.free(without);
        var plain_slots = slots;
        for (&plain_slots) |*slot| slot.waits = false;
        const plain = try build(testing.allocator, &plain_slots, .{ .stack_pointer = true, .tls_base = true });
        defer testing.allocator.free(plain);
        try testing.expectEqualSlices(u8, plain, without);
    }

    for ([_]bool{ false, true }) |is_64| {
        const bytes = try build(testing.allocator, &slots, .{ .stack_pointer = true, .tls_base = true, .is_64 = is_64 });
        defer testing.allocator.free(bytes);
        var module = try reader.readModule(testing.allocator, bytes);
        defer module.deinit();

        const pointer: wtypes.ValType = if (is_64) .i64 else .i32;
        try testing.expectEqual(@as(usize, 4 + 1 + 2), module.imports.items.len);
        try testing.expectEqualStrings("__stack_pointer", module.imports.items[5].field_name);
        try testing.expectEqualStrings("__tls_base", module.imports.items[6].field_name);
        try testing.expectEqual(@as(usize, 3), module.globals.items.len);
        for (module.globals.items) |global| {
            try testing.expectEqual(pointer, global.type.val_type);
            try testing.expectEqual(wtypes.Mutability.mutable, global.type.mutability);
        }

        // Four imports, two wrappers, and the start function.
        try testing.expectEqual(@as(usize, 4 + 2 + 1), module.funcs.items.len);
        try testing.expectEqual(@as(u32, 6), module.start_var.?.index);
        try testing.expectEqualSlices(u8, &.{ 0x23, 1, 0x24, 2, 0x0b }, module.funcs.items[6].code_bytes);

        const elements = module.elem_segments.items[0].elem_var_indices.items;
        for ([_]u32{ 0, 4, 2, 5 }, elements) |expected, element| try testing.expectEqual(expected, element.index);

        try testing.expectEqualSlices(u8, &.{
            0x23, 0, 0x23, 1, 0x23, 2, 0x24, 1, // both values, and the one of the main thread
            0x20, 0, 0x20, 1, 0x10, 1, 0x21, 2, // the call
            0x24, 1, 0x24, 0, 0x20, 2, 0x0b,
        }, module.funcs.items[4].code_bytes);
        try testing.expectEqualSlices(u8, &.{
            0x23, 0, 0x23, 1, 0x23, 2, 0x24, 1, 0x10, 3, 0x24, 1, 0x24, 0, 0x0b,
        }, module.funcs.items[5].code_bytes);
    }
}

test "build: a wrapper without thread-local variables" {
    const slots = [_]Slot{.{ .params = &.{}, .results = &.{.i32}, .waits = true }};
    const bytes = try build(testing.allocator, &slots, .{ .stack_pointer = true });
    defer testing.allocator.free(bytes);
    var module = try reader.readModule(testing.allocator, bytes);
    defer module.deinit();
    try testing.expect(module.start_var == null);
    try testing.expectEqual(@as(usize, 1), module.globals.items.len);
    try testing.expectEqualSlices(u8, &.{ 0x23, 0, 0x10, 0, 0x21, 0, 0x24, 0, 0x20, 0, 0x0b }, module.funcs.items[1].code_bytes);
}
