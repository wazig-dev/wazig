extern fn direct(c_int) c_int;
extern fn first(c_int) c_int;
extern fn second(c_int) c_int;

// Only the program knows the addresses of these.
extern fn object(c_int) c_int;
extern fn library(c_int) c_int;
comptime {
    @export(&&object, .{ .name = "object_pointer" });
    @export(&&library, .{ .name = "library_pointer" });
}

export fn call(x: c_int) c_int {
    return direct(x) + first(x) + second(x);
}
