extern fn direct(c_int) c_int;
extern fn first(c_int) c_int;
extern fn second(c_int) c_int;

export fn call(x: c_int) c_int {
    return direct(x) + first(x) + second(x);
}
