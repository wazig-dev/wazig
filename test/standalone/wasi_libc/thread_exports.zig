//! The same as `thread_exports.c`, but for Zig code without libc.
const std = @import("std");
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
var threaded: std.Io.Threaded = undefined;
var task: std.Io.Future(void) = undefined;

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
    for (0..yield_count) |_| {
        threaded.io().sleep(.fromMilliseconds(1), .awake) catch unreachable;
        check(value == id, @src());
    }
    check(std.mem.allEqual(u8, &data, id), @src());
}

fn runThread(id: u8) void {
    check(value == 0, @src());
    value = id;
    useStack(id, if (id == short_value) 1 else 100);
    value = 0;
}

fn waitAgain() i32 {
    const wait = clock.@"[async-lower]wait-for"(5 * std.time.ns_per_ms);
    check(wait & 15 == 1, @src());
    p3.waitable.join(wait >> 4, set);
    return 2 | set << 4;
}

export fn @"[async-lift]wasi:cli/run@0.3.0#run"() i32 {
    check(value == 0, @src());
    value = main_value;
    threaded = .init(std.heap.wasm_allocator, .{});
    for (&threads, first_value..) |*thread, id| {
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

    things.@"[resource-drop]thing"(things.@"[resource-new]thing"(7));
    callback_count += 1;
    check(value == main_value and drop_count == callback_count, @src());

    var list: Slice = undefined;
    environment.@"get-arguments"(&list);
    const arguments = @as([*]const Slice, @ptrFromInt(list.ptr))[0..list.len];
    check(arguments.len == 2, @src());
    check(std.mem.eql(u8, @as([*]const u8, @ptrFromInt(arguments[1].ptr))[0..arguments[1].len], "word"), @src());

    if (callback_count < 5) return waitAgain();
    for (threads) |t| t.join();
    task.await(threaded.io());
    check(value == main_value, @src());
    std.Io.File.stdout().writeStreamingAll(threaded.io(), "ok\n") catch unreachable;
    threaded.deinit();
    run_result.@"[task-return]run"(0);
    return 0;
}

/// The call that drops the resource has not ended, so this one must not change its variables.
export fn @"things#[dtor]thing"(thing: i32) void {
    check(thing == 7, @src());
    check(value == @as(u8, if (drop_count == 0) 0 else destructor_value), @src());
    value = destructor_value;
    useStack(value, 0);
    drop_count += 1;
}
