//! The linker has the debug info of `main` long before the compiler knows which errors `late` returns.

const std = @import("std");

/// The values are far apart, so our WebAssembly linker makes a function for `@tagName`, which needs a name.
const Sparse = enum(u32) { a = 5, b = 100, c = 7000 };

pub fn main(init: std.process.Init) void {
    const count = init.environ_map.count();
    std.debug.print("{s}\n", .{@tagName(@as(Sparse, if (count == 0) .a else .c))});
    slow();
    const result = late(count);
    _ = &result;
}

fn slow() void {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var i: u32 = 0;
        while (i < 200_000) i += 1;
    }
}

fn late(x: usize) !void {
    if (x == 12345) return error.OnlyInLate;
}
