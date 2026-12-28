extern const char __data_end, __dso_handle, __global_base, __heap_base, __stack_high, __stack_low;

int data = 5;
int zero[100];

static int inside(const volatile void *address, const char *low, const char *high) {
    return (const volatile char *)address >= low && (const volatile char *)address < high;
}

__attribute__((export_name("check"))) int check(void) {
    volatile int local = 1;
    if (!inside(&local, &__stack_low, &__stack_high)) return 1;
    if (!inside(&data, &__global_base, &__data_end)) return 2;
    if (!inside(&zero[99], &__global_base, &__data_end)) return 3;
    if (!inside(&__dso_handle, &__global_base, &__data_end)) return 4;
    if (&__heap_base < &__data_end || &__heap_base < &__stack_high) return 5;
    return 0;
}
