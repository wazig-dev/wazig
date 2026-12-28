extern "C" int zero(void);

struct WithConstructor {
    int value;
    WithConstructor() : value(zero() + 42) {}
};

static WithConstructor object;

extern "C" __attribute__((export_name("add"))) int add(int a, int b) { return object.value + a + b; }

extern "C" __attribute__((noinline)) int zero(void) {
    static volatile int value = 0;
    return value;
}
