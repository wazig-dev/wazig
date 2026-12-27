static int dummy(void) {
    return 0;
}

extern __typeof(dummy) hook_a __attribute__((weak, alias("dummy")));
extern __typeof(dummy) hook_b __attribute__((weak, alias("dummy")));

static volatile int constructor_result;

__attribute__((constructor, optnone)) static void initialize(void) {
    constructor_result = hook_a() * 10 + hook_b();
}

int call_hooks(void) {
    int (*a)(void) = hook_a;
    int (*b)(void) = hook_b;
    return a() * 10 + b();
}

int call_dummy(void) {
    return dummy();
}

int read_constructor_result(void) {
    return constructor_result;
}
