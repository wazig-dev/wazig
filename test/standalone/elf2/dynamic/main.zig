extern "c" fn printf([*:0]const u8, ...) c_int;
// glibc sets this variable through another name.
extern "c" var environ: ?[*]?[*:0]u8;
extern fn five() c_int;

pub fn main() void {
    _ = printf("environ %d, library %d\n", @as(c_int, @intFromBool(environ != null)), five());
}
