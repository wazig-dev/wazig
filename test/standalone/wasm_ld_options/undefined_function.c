int missing(int x);
__attribute__((export_name("call"))) int call(void) { return missing(4); }
