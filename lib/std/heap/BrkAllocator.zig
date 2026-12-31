//! Supports targets that have a sbrk-like primitive which includes
//! WebAssembly and single-threaded Linux.
//!
//! On Linux, assumes exclusive access to the brk syscall.
const BrkAllocator = @This();
const builtin = @import("builtin");

const std = @import("../std.zig");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const assert = std.debug.assert;
const math = std.math;

comptime {
    if (!builtin.single_threaded and !builtin.cpu.arch.isWasm()) @compileError("unsupported");
}

pub const State = extern struct {
    mutex: std.atomic.Mutex = .unlocked,
    next_addrs: [size_class_count]usize = @splat(0),
    /// For each size class, points to the freed pointer.
    frees: [size_class_count]usize = @splat(0),
    /// For each big size class, points to the freed pointer.
    big_frees: [big_size_class_count]usize = @splat(0),
    prev_brk: usize = 0,
};

pub var global: State = .{};

inline fn state() *State {
    if (builtin.os.tag.isWasi() and builtin.link_libc) {
        return @extern(*State, .{ .name = "__zig_wasm_brk_allocator" });
    }
    return &global;
}

fn lock() void {
    if (!builtin.single_threaded) {
        const s = state();
        while (!s.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
    }
}

fn unlock() void {
    if (!builtin.single_threaded) {
        state().mutex.unlock();
    }
}

pub const vtable: Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

pub const Error = Allocator.Error;

const max_usize = math.maxInt(usize);
const ushift = math.Log2Int(usize);
const bigpage_size: comptime_int = @max(64 * 1024, std.heap.page_size_max);
const bigpage_count = max_usize / bigpage_size;

/// Because of storing free list pointers, the minimum size class is 3.
const min_class = math.log2(math.ceilPowerOfTwoAssert(usize, 1 + @sizeOf(usize)));
const size_class_count = math.log2(bigpage_size) - min_class;
/// 0 - 1 bigpage
/// 1 - 2 bigpages
/// 2 - 4 bigpages
/// etc.
const big_size_class_count = math.log2(bigpage_count) + 1;

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, return_address: usize) ?[*]u8 {
    _ = ctx;
    _ = return_address;
    // Make room for the freelist next pointer.
    const actual_len = @max(len +| @sizeOf(usize), alignment.toByteUnits());
    const slot_size = math.ceilPowerOfTwo(usize, actual_len) catch return null;
    const class = math.log2(slot_size) - min_class;
    lock();
    defer unlock();
    const s = state();
    if (class < size_class_count) {
        const addr = a: {
            const top_free_ptr = s.frees[class];
            if (top_free_ptr != 0) {
                const node: *usize = @ptrFromInt(top_free_ptr + (slot_size - @sizeOf(usize)));
                s.frees[class] = node.*;
                break :a top_free_ptr;
            }

            const next_addr = s.next_addrs[class];
            if (next_addr % bigpage_size == 0) {
                const addr = allocBigPages(1);
                if (addr == 0) return null;
                //std.debug.print("allocated fresh slot_size={d} class={d} addr=0x{x}\n", .{
                //    slot_size, class, addr,
                //});
                s.next_addrs[class] = addr + slot_size;
                break :a addr;
            } else {
                s.next_addrs[class] = next_addr + slot_size;
                break :a next_addr;
            }
        };
        return @ptrFromInt(addr);
    }
    return @ptrFromInt(allocBigPages(slot_size / bigpage_size));
}

fn resize(
    ctx: *anyopaque,
    buf: []u8,
    alignment: Alignment,
    new_len: usize,
    return_address: usize,
) bool {
    _ = ctx;
    _ = return_address;
    // We don't want to move anything from one size class to another, but we
    // can recover bytes in between powers of two. `free` finds the size class
    // with the new length, so the slot has to have the same size.
    const buf_align = alignment.toByteUnits();
    const old_actual_len = @max(buf.len + @sizeOf(usize), buf_align);
    const new_actual_len = @max(new_len +| @sizeOf(usize), buf_align);
    const old_slot_size = math.ceilPowerOfTwoAssert(usize, old_actual_len);
    const new_slot_size = math.ceilPowerOfTwo(usize, new_actual_len) catch return false;
    return old_slot_size == new_slot_size;
}

fn remap(
    context: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    new_len: usize,
    return_address: usize,
) ?[*]u8 {
    return if (resize(context, memory, alignment, new_len, return_address)) memory.ptr else null;
}

fn free(
    ctx: *anyopaque,
    buf: []u8,
    alignment: Alignment,
    return_address: usize,
) void {
    _ = ctx;
    _ = return_address;
    const buf_align = alignment.toByteUnits();
    const actual_len = @max(buf.len + @sizeOf(usize), buf_align);
    const slot_size = math.ceilPowerOfTwoAssert(usize, actual_len);
    const class = math.log2(slot_size) - min_class;
    const addr = @intFromPtr(buf.ptr);
    lock();
    defer unlock();
    const s = state();
    if (class < size_class_count) {
        const node: *usize = @ptrFromInt(addr + (slot_size - @sizeOf(usize)));
        node.* = s.frees[class];
        s.frees[class] = addr;
    } else {
        const node: *usize = @ptrFromInt(addr + (slot_size - @sizeOf(usize)));
        const big_class = math.log2(slot_size / bigpage_size);
        node.* = s.big_frees[big_class];
        s.big_frees[big_class] = addr;
    }
}

/// Asserts that `pow2_pages` is a power of two.
fn allocBigPages(pow2_pages: usize) usize {
    assert(math.isPowerOfTwo(pow2_pages));
    const slot_size_bytes = pow2_pages * bigpage_size;
    const class = math.log2(pow2_pages);
    const s = state();

    const top_free_ptr = s.big_frees[class];
    if (top_free_ptr != 0) {
        const node: *usize = @ptrFromInt(top_free_ptr + (slot_size_bytes - @sizeOf(usize)));
        s.big_frees[class] = node.*;
        return top_free_ptr;
    }

    if (builtin.cpu.arch.isWasm()) {
        comptime assert(std.heap.page_size_max == std.heap.page_size_min);
        const page_size = std.heap.page_size_max;
        const pages_per_bigpage = bigpage_size / page_size;
        const page_index = @wasmMemoryGrow(0, pow2_pages * pages_per_bigpage);
        if (page_index == -1) return 0;
        return @as(usize, @intCast(page_index)) * page_size;
    } else if (builtin.os.tag == .linux) {
        const prev_brk = s.prev_brk;
        const start_brk = if (prev_brk == 0)
            std.mem.alignForward(usize, std.os.linux.brk(0), bigpage_size)
        else
            prev_brk;
        const end_brk = start_brk + pow2_pages * bigpage_size;
        const new_prev_brk = std.os.linux.brk(end_brk);
        s.prev_brk = new_prev_brk;
        if (new_prev_brk != end_brk) return 0;
        return start_brk;
    } else {
        @compileError("no sbrk-like OS primitive available");
    }
}

const test_ally: Allocator = .{
    .ptr = undefined,
    .vtable = &vtable,
};

test "small allocations - free in same order" {
    var list: [513]*u64 = undefined;

    var i: usize = 0;
    while (i < 513) : (i += 1) {
        const ptr = try test_ally.create(u64);
        list[i] = ptr;
    }

    for (list) |ptr| {
        test_ally.destroy(ptr);
    }
}

test "small allocations - free in reverse order" {
    var list: [513]*u64 = undefined;

    var i: usize = 0;
    while (i < 513) : (i += 1) {
        const ptr = try test_ally.create(u64);
        list[i] = ptr;
    }

    i = list.len;
    while (i > 0) {
        i -= 1;
        const ptr = list[i];
        test_ally.destroy(ptr);
    }
}

test "large allocations" {
    const ptr1 = try test_ally.alloc(u64, 42768);
    const ptr2 = try test_ally.alloc(u64, 52768);
    test_ally.free(ptr1);
    const ptr3 = try test_ally.alloc(u64, 62768);
    test_ally.free(ptr3);
    test_ally.free(ptr2);
}

test "very large allocation" {
    try std.testing.expectError(error.OutOfMemory, test_ally.alloc(u8, math.maxInt(usize)));
}

test "realloc" {
    var slice = try test_ally.alignedAlloc(u8, .of(u32), 1);
    defer test_ally.free(slice);
    slice[0] = 0x12;

    // This reallocation should keep its pointer address.
    const old_slice = slice;
    slice = try test_ally.realloc(slice, 2);
    try std.testing.expect(old_slice.ptr == slice.ptr);
    try std.testing.expect(slice[0] == 0x12);
    slice[1] = 0x34;

    // This requires upgrading to a larger size class
    slice = try test_ally.realloc(slice, 17);
    try std.testing.expect(slice[0] == 0x12);
    try std.testing.expect(slice[1] == 0x34);
}

test "shrink" {
    var slice = try test_ally.alloc(u8, 20);
    defer test_ally.free(slice);

    @memset(slice, 0x11);

    try std.testing.expect(test_ally.resize(slice, 17));
    slice = slice[0..17];

    for (slice) |b| {
        try std.testing.expect(b == 0x11);
    }

    try std.testing.expect(test_ally.resize(slice, 16));
    slice = slice[0..16];

    for (slice) |b| {
        try std.testing.expect(b == 0x11);
    }
}

test "large object - grow" {
    if (builtin.os.tag == .linux) return error.SkipZigTest;

    var slice1 = try test_ally.alloc(u8, bigpage_size * 2 - 20);
    defer test_ally.free(slice1);

    const old = slice1;
    // The slot only has room for the pointer of the free list.
    slice1 = try test_ally.realloc(slice1, bigpage_size * 2 - @sizeOf(usize));
    try std.testing.expectEqual(slice1.ptr, old.ptr);
    try std.testing.expect(!test_ally.resize(slice1, bigpage_size * 2 - @sizeOf(usize) + 1));
    try std.testing.expect(!test_ally.resize(slice1, math.maxInt(usize)));

    slice1 = try test_ally.realloc(slice1, bigpage_size * 2);
    slice1 = try test_ally.realloc(slice1, bigpage_size * 2 + 1);
}

test "resize only in the same size class" {
    // `free` gets the new length. If this finds another size class than `alloc`, the next `alloc` of the old length
    // does not get the same memory.
    const first_bit = math.log2(@sizeOf(usize)) + 1;
    const last_bit = math.log2(bigpage_size) + 3;
    var lens: [3 * (last_bit - first_bit + 1)]usize = undefined;
    for (0..lens.len / 3) |i| {
        const max_len = (@as(usize, 1) << @intCast(first_bit + i)) - @sizeOf(usize);
        lens[3 * i ..][0..3].* = .{ max_len - 1, max_len, max_len + 1 };
    }
    for ([_]Alignment{ .@"1", .@"64", .fromByteUnits(bigpage_size) }) |alignment| {
        for (lens) |old_len| for (lens) |new_len| {
            const ptr = test_ally.rawAlloc(old_len, alignment, @returnAddress()).?;
            const is_resized = test_ally.rawResize(ptr[0..old_len], alignment, new_len, @returnAddress());
            const old_size = @max(old_len + @sizeOf(usize), alignment.toByteUnits());
            const new_size = @max(new_len + @sizeOf(usize), alignment.toByteUnits());
            try std.testing.expectEqual(
                try math.ceilPowerOfTwo(usize, old_size) == try math.ceilPowerOfTwo(usize, new_size),
                is_resized,
            );
            test_ally.rawFree(ptr[0..if (is_resized) new_len else old_len], alignment, @returnAddress());

            const again = test_ally.rawAlloc(old_len, alignment, @returnAddress()).?;
            defer test_ally.rawFree(again[0..old_len], alignment, @returnAddress());
            try std.testing.expectEqual(ptr, again);
        };
    }
}

test "realloc small object to large object" {
    var slice = try test_ally.alloc(u8, 70);
    defer test_ally.free(slice);
    slice[0] = 0x12;
    slice[60] = 0x34;

    // This requires upgrading to a large object
    const large_object_size = bigpage_size * 2 + 50;
    slice = try test_ally.realloc(slice, large_object_size);
    try std.testing.expect(slice[0] == 0x12);
    try std.testing.expect(slice[60] == 0x34);
}

test "shrink large object to large object" {
    var slice = try test_ally.alloc(u8, bigpage_size * 2 + 50);
    defer test_ally.free(slice);
    slice[0] = 0x12;
    slice[60] = 0x34;

    try std.testing.expect(test_ally.resize(slice, bigpage_size * 2 + 1));
    slice = slice[0 .. bigpage_size * 2 + 1];
    try std.testing.expect(slice[0] == 0x12);
    try std.testing.expect(slice[60] == 0x34);

    try std.testing.expect(test_ally.resize(slice, bigpage_size * 2 + 1));
    try std.testing.expect(slice[0] == 0x12);
    try std.testing.expect(slice[60] == 0x34);

    slice = try test_ally.realloc(slice, bigpage_size * 2);
    try std.testing.expect(slice[0] == 0x12);
    try std.testing.expect(slice[60] == 0x34);
}

test "realloc large object to small object" {
    var slice = try test_ally.alloc(u8, bigpage_size * 2 + 50);
    defer test_ally.free(slice);
    slice[0] = 0x12;
    slice[16] = 0x34;

    slice = try test_ally.realloc(slice, 19);
    try std.testing.expect(slice[0] == 0x12);
    try std.testing.expect(slice[16] == 0x34);
}

test "objects of size 1024 and 2048" {
    const slice = try test_ally.alloc(u8, 1025);
    const slice2 = try test_ally.alloc(u8, 3000);

    test_ally.free(slice);
    test_ally.free(slice2);
}

test "standard allocator tests" {
    try std.heap.testAllocator(test_ally);
    try std.heap.testAllocatorAligned(test_ally);
}
