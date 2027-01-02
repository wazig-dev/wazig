//! Without libc, `std.Thread` has the same problem as the C program in `import_waits.c`, and the same solution.
const std = @import("std");
const p3 = std.os.wasi.p3;

extern "$root" fn @"[thread-yield]"() i32;
extern "$root" fn @"[waitable-set-wait]"(set: i32, event: *[2]i32) i32;

const main_id = 1;
const other_id = 2;

threadlocal var value: u32 = 0;
var turns: u32 = 0;
var done = false;

noinline fn getValue() u32 {
    return @as(*volatile u32, &value).*;
}

fn runOther() void {
    value = other_id;
    while (!done) {
        turns += 1;
        _ = @"[thread-yield]"();
        if (getValue() != other_id) @panic("wrong variables after thread.yield");
    }
}

fn useImports(id: u32) void {
    value = id;
    const before = p3.getStackPointer();
    for (0..10) |_| {
        const old_turns = turns;
        _ = @"[thread-yield]"();
        if (getValue() != id or turns == old_turns) @panic("wrong variables after thread.yield");
        if (p3.getStackPointer() != before) @panic("wrong stack pointer after thread.yield");

        // On a busy computer, a short wait can end before the call returns. Then there is no subtask to wait for.
        var duration: u64 = 2 * std.time.ns_per_ms;
        const wait = while (true) : (duration *= 2) {
            const wait: u32 = @bitCast(p3.@"wait-for"(duration));
            if (wait & 0xf == 1) break wait;
        };
        const subtask: i32 = @intCast(wait >> 4);
        const set = p3.waitable_set.new();
        p3.waitable.join(subtask, set);
        var event: [2]i32 = undefined;
        _ = @"[waitable-set-wait]"(set, &event);
        if (getValue() != id or event[0] != subtask) @panic("wrong variables after waitable-set.wait");
        if (p3.getStackPointer() != before) @panic("wrong stack pointer after waitable-set.wait");
        p3.waitable.join(subtask, 0);
        p3.subtask.drop(subtask);
        p3.waitable_set.drop(set);
    }
}

pub fn main(init: std.process.Init) !void {
    const other = try std.Thread.spawn(.{}, runOther, .{});
    const thread = try std.Thread.spawn(.{}, useImports, .{other_id + 1});
    useImports(main_id);
    thread.join();
    done = true;
    other.join();
    try std.Io.File.stdout().writeStreamingAll(init.io, "ok\n");
}
