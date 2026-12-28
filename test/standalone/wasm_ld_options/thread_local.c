static _Thread_local int counter = 3;
__attribute__((export_name("get"))) int get(void) { return counter++; }
