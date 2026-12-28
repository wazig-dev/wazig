var seven: i32 = 7;
var zeros: [1000]i32 = @splat(0);

export fn sum() i32 {
    var result = @as(*volatile i32, &seven).*;
    for (&zeros) |*zero| result |= @as(*volatile i32, zero).*;
    return result;
}
