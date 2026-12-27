#include <stdint.h>

__attribute__((noinline)) static int add1(int x) {
    return x + 1;
}

__attribute__((noinline)) static int add2(int x) {
    return x + 2;
}

__attribute__((export_name("check"))) int check(int which) {
    uintptr_t a = (uintptr_t)&add1;
    uintptr_t b = (uintptr_t)&add2;
    int (*function)(int) = which ? add2 : add1;
    if ((a < b ? a : b) != 17) return 100;
    return function(40) - 42;
}
