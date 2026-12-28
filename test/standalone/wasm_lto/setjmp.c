#include <setjmp.h>
#include <stdio.h>

static jmp_buf env;

__attribute__((noinline)) static void jump(int x) { longjmp(env, x); }

int main(int argc, char **argv) {
    const int result = setjmp(env);
    if (result == 0) jump(argc + 2);
    printf("%d\n", result);
    return 0;
}
