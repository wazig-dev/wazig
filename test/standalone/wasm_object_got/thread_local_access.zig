extern threadlocal var counter: c_int;

export fn check() c_int {
    return counter;
}
