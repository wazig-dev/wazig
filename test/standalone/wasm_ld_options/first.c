static volatile int result = 1;
int twice_defined = 10;
__attribute__((noinline)) int value(void) { return result; }
