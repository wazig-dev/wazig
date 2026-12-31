//! A Zig program that calls C functions, with link-time optimization.

const Numbers = extern struct { first: c_int, second: c_int };
const Mixed = extern struct { number: f64, integer: c_int };

extern fn add(numbers: *Numbers) f128;
extern fn c_main() c_int;

fn returnsSum(comptime name: []const u8, comptime Result: type) bool {
    const Function = fn (c_long, c_long, c_long, c_long, c_long, Mixed, c_long, Mixed) callconv(.c) Result;
    const function = @extern(*const Function, .{ .name = name });
    const result = function(0, 0, 0, 0, 0, .{ .number = 1, .integer = 2 }, 0, .{ .number = 3, .integer = 4 });
    return if (@typeInfo(Result) == .vector) result[0] == 4321 else result == 4321;
}

pub fn main() u8 {
    var numbers: Numbers = undefined;
    const volatile_numbers: *volatile Numbers = &numbers;
    volatile_numbers.first = 1;
    numbers = .{ .first = volatile_numbers.first, .second = 2 };
    if (add(&numbers) != 3 or numbers.second != 0) return 10;
    if (!returnsSum("sum_floats", @Vector(4, f32))) return 11;
    if (!returnsSum("sum_shorts", @Vector(4, c_short))) return 12;
    if (!returnsSum("sum_longs", @Vector(16, c_longlong))) return 13;
    if (!returnsSum("sum_quad", f128)) return 14;
    return @intCast(c_main());
}
