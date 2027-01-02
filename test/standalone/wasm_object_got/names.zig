const First = enum { red, green };
const Second = enum { red, blue };

var index: u8 = 1;

export fn check() u32 {
    const second: Second = @fromBackingInt(@intCast(index));
    const err: anyerror = if (index == 1) error.Blue else error.Green;
    if (!equal(@tagName(second), "blue")) return 1;
    if (!equal(@errorName(err), "Blue")) return 2;
    if (!equal(@tagName(@as(First, @fromBackingInt(@intCast(index - 1)))), "red")) return 3;
    return 0;
}

fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}
