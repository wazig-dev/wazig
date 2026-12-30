const Function = fn () callconv(.c) void;
const function = @extern(?*const Function, .{ .name = "f", .linkage = .weak });
const pointer = @extern([*c]const u32, .{ .name = "p", .linkage = .weak });
const other_pointer = @extern([*c]const u32, .{ .name = "q", .linkage = .weak });

export fn compare() bool {
    return comptime function == null;
}
export fn unwrap() void {
    const S = struct {
        const unwrapped = function.?;
    };
    S.unwrapped();
}
export fn cast() u32 {
    const S = struct {
        const casted: *const u32 = pointer;
    };
    return S.casted.*;
}
export fn compareBoth() bool {
    return comptime pointer == other_pointer;
}
export fn compareSame() bool {
    return comptime function == function;
}

// error
//
// :7:30: error: unable to resolve comptime value
// :7:30: note: only the linker knows whether a weak extern is null
// :7:12: note: 'comptime' keyword forces comptime evaluation
// :11:35: error: unable to resolve comptime value
// :11:35: note: only the linker knows whether a weak extern is null
// :11:35: note: initializer of container-level variable must be comptime-known
// :17:36: error: unable to resolve comptime value
// :17:36: note: only the linker knows whether a weak extern is null
// :17:36: note: initializer of container-level variable must be comptime-known
// :22:21: error: unable to resolve comptime value
// :22:21: note: only the linker knows whether a weak extern is null
// :22:12: note: 'comptime' keyword forces comptime evaluation
