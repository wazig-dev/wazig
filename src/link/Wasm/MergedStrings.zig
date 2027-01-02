//! The strings of the data segments that only have strings. The output has each string once, also at the
//! end of a longer one.

const std = @import("std");
const mem = std.mem;
const assert = std.debug.assert;
const Allocator = mem.Allocator;

const Wasm = @import("../Wasm.zig");
const MovedString = @import("CustomSections.zig").MovedString;
const MergedStrings = @This();

/// The content of the segment `__merged_strings`.
bytes: std.ArrayList(u8) = .empty,
/// The segments whose strings are in `bytes`. The output does not have them.
segments: std.AutoHashMapUnmanaged(Wasm.DataSegmentId, Range) = .empty,
moved: std.ArrayList(MovedString) = .empty,

/// Part of `moved`.
const Range = struct { off: u32, len: u32 };

pub fn clear(ms: *MergedStrings) void {
    ms.bytes.clearRetainingCapacity();
    ms.segments.clearRetainingCapacity();
    ms.moved.clearRetainingCapacity();
}

pub fn deinit(ms: *MergedStrings, gpa: Allocator) void {
    ms.bytes.deinit(gpa);
    ms.segments.deinit(gpa);
    ms.moved.deinit(gpa);
}

/// Returns null if the strings of the segment were not merged.
pub fn outputOffset(ms: *const MergedStrings, location: Wasm.DataLoc) ?u33 {
    const range = ms.segments.get(location.segment) orelse return null;
    return MovedString.outputOffset(ms.moved.items[range.off..][0..range.len], location.offset);
}

pub fn collect(ms: *MergedStrings, wasm: *const Wasm, segments: []const Wasm.DataSegmentId) Allocator.Error!void {
    const gpa = wasm.base.comp.gpa;
    assert(ms.segments.count() == 0);
    var strings: std.array_hash_map.String(void) = .empty;
    defer strings.deinit(gpa);
    for (segments) |segment| {
        const content = mergeableContent(wasm, segment) orelse continue;
        const first = ms.moved.items.len;
        try ms.addAll(gpa, content, &strings);
        try ms.segments.putNoClobber(gpa, segment, .{
            .off = @intCast(first),
            .len = @intCast(ms.moved.items.len - first),
        });
    }
    try ms.layOut(gpa, strings.keys());
}

fn mergeableContent(wasm: *const Wasm, id: Wasm.DataSegmentId) ?[]const u8 {
    const segment = switch (id.unpack(wasm)) {
        .object => |i| i.ptr(wasm),
        else => return null,
    };
    const flags = segment.flags;
    if (!flags.strings or flags.tls or flags.is_passive or segment.payload.off == .none) return null;
    if (flags.alignment != .none and flags.alignment != .@"1") return null;
    // Programs can use such a section as an array.
    if (Wasm.isCIdentifier(segment.name.slice(wasm).?)) return null;
    const relocs = segment.relocations(wasm);
    if (relocs.slice.len != 0 and relocs.slice.offsets(wasm)[0] < relocs.end) return null;
    const content = segment.payload.slice(wasm);
    return if (mem.endsWith(u8, content, "\x00")) content else null;
}

/// Until `layOut`, the output offsets are indexes into `strings`.
fn addAll(
    ms: *MergedStrings,
    gpa: Allocator,
    content: []const u8,
    strings: *std.array_hash_map.String(void),
) Allocator.Error!void {
    var pos: usize = 0;
    while (pos < content.len) {
        const end = mem.findScalarPos(u8, content, pos, 0).?;
        const gop = try strings.getOrPut(gpa, content[pos..end]);
        try ms.moved.append(gpa, .{ .input_offset = @intCast(pos), .output_offset = @intCast(gop.index) });
        pos = end + 1;
    }
}

fn layOut(ms: *MergedStrings, gpa: Allocator, strings: []const []const u8) Allocator.Error!void {
    const order = try gpa.alloc(u32, strings.len);
    defer gpa.free(order);
    for (order, 0..) |*index, i| index.* = @intCast(i);
    mem.sortUnstable(u32, order, strings, comesBefore);

    const offsets = try gpa.alloc(u32, strings.len);
    defer gpa.free(offsets);
    var previous: []const u8 = "";
    for (order, 0..) |index, i| {
        const string = strings[index];
        if (i == 0 or !mem.endsWith(u8, previous, string)) {
            try ms.bytes.appendSlice(gpa, string);
            try ms.bytes.append(gpa, 0);
            previous = string;
        }
        offsets[index] = @intCast(ms.bytes.items.len - 1 - string.len);
    }
    for (ms.moved.items) |*moved| moved.output_offset = offsets[moved.output_offset];
}

/// Compares the strings from their ends, so that a string comes after all longer ones with the same end.
fn comesBefore(strings: []const []const u8, a_index: u32, b_index: u32) bool {
    const a = strings[a_index];
    const b = strings[b_index];
    for (1..@min(a.len, b.len) + 1) |i| {
        const a_byte = a[a.len - i];
        const b_byte = b[b.len - i];
        if (a_byte != b_byte) return a_byte < b_byte;
    }
    return a.len > b.len;
}

test MergedStrings {
    const gpa = std.testing.allocator;
    var ms: MergedStrings = .{};
    defer ms.deinit(gpa);
    var strings: std.array_hash_map.String(void) = .empty;
    defer strings.deinit(gpa);
    const contents = [_][]const u8{ "abc\x00", "bc\x00\x00xbc\x00", "abc\x00c\x00d\x00" };
    for (contents) |content| try ms.addAll(gpa, content, &strings);
    try ms.layOut(gpa, strings.keys());

    try std.testing.expectEqual(4 + 4 + 2, ms.bytes.items.len);
    var i: usize = 0;
    for (contents) |content| {
        var it = mem.splitScalar(u8, content[0 .. content.len - 1], 0);
        while (it.next()) |string| : (i += 1) {
            const moved = ms.moved.items[i];
            try std.testing.expectEqualStrings(string, content[moved.input_offset..][0..string.len]);
            try std.testing.expectEqualStrings(string, mem.sliceTo(ms.bytes.items[moved.output_offset..], 0));
        }
    }
    try std.testing.expectEqual(i, ms.moved.items.len);
}
