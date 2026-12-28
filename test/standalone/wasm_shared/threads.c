#define EXPORT __attribute__((visibility("default")))

static int shared = 10;
static int *volatile shared_pointer = &shared;
static int zeros[100];
static _Thread_local int value = 3;
static _Thread_local int zero;
static _Thread_local int *pointer = &shared;

EXPORT int next(void) {
    *pointer += 1;
    zeros[50] += 1;
    zero += 1;
    value += 1;
    return value * 1000 + *shared_pointer * 10 + zero + zeros[50] * 100000;
}
