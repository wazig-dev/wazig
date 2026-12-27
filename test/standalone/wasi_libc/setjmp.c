#include <setjmp.h>
#include <stdio.h>

static jmp_buf outer;
static jmp_buf inner;
static int jump_to_outer;

__attribute__((noinline)) static void jump_deepest(int value) {
    if (jump_to_outer) {
        longjmp(outer, value);
    } else {
        longjmp(inner, value);
    }
}

__attribute__((noinline)) static void jump_deeper(int value) {
    jump_deepest(value);
}

__attribute__((noinline)) static void jump_deep(int value) {
    jump_deeper(value);
}

static int test_nested(void) {
    int outer_result = setjmp(outer);
    if (outer_result == 0) {
        int inner_result = setjmp(inner);
        if (inner_result == 0) {
            jump_to_outer = 0;
            jump_deep(7);
        }
        if (inner_result != 7) return 1;
        jump_to_outer = 1;
        jump_deep(9);
    }
    return outer_result == 9 ? 0 : 2;
}

static int test_zero(void) {
    int result = setjmp(inner);
    if (result == 0) {
        jump_to_outer = 0;
        jump_deep(0);
    }
    return result == 1 ? 0 : 3;
}

int main(void) {
    int result = test_nested();
    if (result != 0) return result;
    result = test_zero();
    if (result != 0) return result;
    puts("ok");
    return 0;
}
