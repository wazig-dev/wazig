#define EXPORT __attribute__((visibility("default")))

EXPORT int counter = 40;
EXPORT int zeros[100];
static int hidden = 100;

// The loader defines these.
extern int host_data;
int host_function(int x);
extern int missing __attribute__((weak));

EXPORT int twice(int x) { return 2 * x; }
static int thrice(int x) { return 3 * x; }

// These need addresses that are only known at runtime. `volatile` keeps them in memory.
static int *volatile pointers[] = {&counter, &hidden, &host_data, &missing};
static int (*volatile functions[])(int) = {twice, thrice, host_function};

__attribute__((constructor)) static void initialize(void) { counter++; }

EXPORT int run(int x) {
    int sum = pointers[3] ? 1000000 : 0;
    for (int i = 0; i < 3; i++) sum += *pointers[i] + functions[i](x);
    for (int i = 0; i < 100; i++) sum += zeros[i]++;
    int (*volatile address)(int) = twice;
    return sum + (address == functions[0]) * 10000;
}
