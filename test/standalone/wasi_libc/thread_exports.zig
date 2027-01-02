//! The same as `thread_exports.c`, but for Zig code without libc.
const std = @import("std");
const options = @import("options");
const p3 = std.os.wasi.p3;

const clock = struct {
    extern "wasi:clocks/monotonic-clock@0.3.0" fn @"[async-lower]wait-for"(nanoseconds: u64) i32;
};
const environment = struct {
    extern "wasi:cli/environment@0.3.0" fn @"get-arguments"(result: *Slice) void;
};
const run_result = struct {
    extern "[export]wasi:cli/run@0.3.0" fn @"[task-return]run"(is_err: i32) void;
};
const things = struct {
    extern "[export]things" fn @"[resource-new]thing"(thing: i32) i32;
    extern "[export]things" fn @"[resource-drop]thing"(handle: i32) void;
};

/// See `thread_exports_object.zig`.
extern fn start_zig_threads(first_value: c_int) void;
extern fn join_zig_threads() void;

/// Wasmtime 52 writes pointers with 32 bits, also on wasm64.
const Slice = extern struct { ptr: u32, len: u32 };

const main_value = 1;
const short_value = 2;
const first_value = 3;
const destructor_value = 100;

threadlocal var value: u8 = 0;
var threads: [3]std.Thread = undefined;
var set: i32 = undefined;
var callback_count: u32 = 0;
var drop_count: u32 = 0;
var realloc_value: u8 = 0;
var overflow = false;
var threaded: std.Io.Threaded = undefined;
var task: std.Io.Future(void) = undefined;
var turn: std.Io.Mutex = .init;

fn check(ok: bool, src: std.lang.SourceLocation) void {
    if (ok) return;
    std.debug.print("{s}:{d}: failed\n", .{ src.file, src.line });
    std.process.exit(1);
}

/// Uses a part of the stack, and lets other threads run.
noinline fn useStack(id: u8, yield_count: u32) void {
    var data: [10_000]u8 = undefined;
    @memset(&data, id);
    std.mem.doNotOptimizeAway(&data);
    const io = threaded.io();
    for (0..yield_count) |_| {
        turn.lockUncancelable(io);
        io.sleep(.fromMilliseconds(1), .awake) catch unreachable;
        turn.unlock(io);
        check(value == id, @src());
    }
    check(std.mem.allEqual(u8, &data, id), @src());
}

/// Needs more stack than wasi-libc would give it.
pub export fn cabi_realloc(_: ?[*]u8, _: usize, alignment: usize, new_len: usize) ?[*]u8 {
    var data: [40_000]u8 = @splat(1);
    std.mem.doNotOptimizeAway(&data);
    realloc_value = value;
    return std.heap.wasm_allocator.rawAlloc(new_len, .fromByteUnits(alignment), @returnAddress());
}

fn checkArguments(id: u8) void {
    var list: Slice = undefined;
    environment.@"get-arguments"(&list);
    check(realloc_value == id and value == id, @src());
    const arguments = @as([*]const Slice, @ptrFromInt(list.ptr))[0..list.len];
    check(arguments.len == 2, @src());
    const argument = @as([*]const u8, @ptrFromInt(arguments[1].ptr))[0..arguments[1].len];
    overflow = std.mem.eql(u8, argument, "overflow");
    check(overflow or std.mem.eql(u8, argument, "word"), @src());
}

fn runThread(id: u8) void {
    check(value == 0, @src());
    value = id;
    checkArguments(id);
    useStack(id, if (id == short_value) 1 else 50);
    checkArguments(id);
    value = 0;
}

export fn run_thread(id: usize) ?*anyopaque {
    runThread(@intCast(id));
    return null;
}

/// The destructor interrupts this call, so it must not change its variables.
fn drop() void {
    const old_count = drop_count;
    things.@"[resource-drop]thing"(things.@"[resource-new]thing"(7));
    check(value == main_value and drop_count == old_count + 1, @src());
}

fn waitAgain() i32 {
    // On a busy computer, a short wait can end before the call returns. Then there is no callback.
    var duration: u64 = 5 * std.time.ns_per_ms;
    const wait = while (true) : (duration *= 2) {
        const wait = clock.@"[async-lower]wait-for"(duration);
        if (wait & 15 == 1) break wait;
    };
    p3.waitable.join(wait >> 4, set);
    return 2 | set << 4;
}

export fn @"[async-lift]wasi:cli/run@0.3.0#run"() i32 {
    check(value == 0, @src());
    value = main_value;
    threaded = .init(std.heap.wasm_allocator, .{});
    checkArguments(main_value);
    // Before the program has other threads, and again in each callback.
    drop();
    if (options.with_object) start_zig_threads(first_value) else for (&threads, first_value..) |*thread, id| {
        thread.* = std.Thread.spawn(.{}, runThread, .{@as(u8, @intCast(id))}) catch unreachable;
    }
    task = threaded.io().concurrent(runThread, .{first_value + threads.len}) catch unreachable;
    useStack(main_value, 3);
    set = p3.waitable_set.new();
    return waitAgain();
}

export fn @"[callback][async-lift]wasi:cli/run@0.3.0#run"(event: i32, subtask: i32, state: i32) i32 {
    check(event == 1 and state == 2, @src());
    p3.waitable.join(subtask, 0);
    p3.subtask.drop(subtask);

    check(value == main_value, @src());
    useStack(main_value, 2);

    // The memory of this thread is free before the next call.
    const thread = std.Thread.spawn(.{}, runThread, .{short_value}) catch unreachable;
    thread.join();

    drop();
    checkArguments(main_value);
    callback_count += 1;
    if (callback_count < 5) return waitAgain();
    if (options.with_object) join_zig_threads() else for (threads) |t| t.join();
    task.await(threaded.io());
    check(value == main_value, @src());
    std.Io.File.stdout().writeStreamingAll(threaded.io(), "ok\n") catch unreachable;
    threaded.deinit();
    run_result.@"[task-return]run"(0);
    return 0;
}

/// As large as the stack.
noinline fn useWholeStack() void {
    var data: [1024 * 1024]u8 = @splat(1);
    std.mem.doNotOptimizeAway(&data);
}

export fn @"things#[dtor]thing"(thing: i32) void {
    check(thing == 7, @src());
    check(value == @as(u8, if (drop_count == 0) 0 else destructor_value), @src());
    value = destructor_value;
    useStack(value, 0);
    drop_count += 1;
    if (overflow) useWholeStack();
}
