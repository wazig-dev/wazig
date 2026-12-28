// Uses indexes and addresses that change if a linker joins objects.
#include <stdio.h>

int call_static(int);
extern int value;

static int twice(int i) { return i * 2; }
static int (*volatile functions[])(int) = {call_static, twice};
static int *volatile pointer = &value;

int run(void) { return functions[0](1) + functions[1](1) + *pointer + value; }

int main(void) {
    printf("%d\n", run());
    return 0;
}
