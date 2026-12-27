extern "C" inline int area(int a, int b) {
    return a * b;
}

extern "C" __attribute__((export_name("area"))) int area_abi(int a, int b) {
    return area(a, b) + 1;
}

extern "C" __attribute__((export_name("call_area"))) int call_area_abi(int a, int b) {
    int (*function)(int, int) = area;
    return function(a, b);
}
