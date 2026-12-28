extern int other;
__asm__(".globaltype host_value, i32, immutable\n");

__attribute__((visibility("hidden"))) int *other_address(void) { return &other; }

__attribute__((visibility("hidden"))) int get_host_value(void) {
    int value;
    __asm__("global.get host_value\n"
            "local.set %0"
            : "=r"(value));
    return value;
}
