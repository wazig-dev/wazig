extern _Thread_local int missing;
__attribute__((export_name("get"))) int get(void) { return missing; }
