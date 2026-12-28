__attribute__((weak)) int value(void) { return 2; }
int maybe(void) __attribute__((alias("value")));
