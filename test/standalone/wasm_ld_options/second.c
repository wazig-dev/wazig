static volatile int result = 2;
int twice_defined = 20;
__attribute__((noinline)) int value(void) { return result; }
__attribute__((export_name("get"))) int get(void) { return *(volatile int *)&twice_defined + value(); }
