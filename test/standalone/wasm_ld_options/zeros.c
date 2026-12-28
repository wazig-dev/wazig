static volatile int zero;
__attribute__((export_name("get"))) int get(void) { return zero; }
