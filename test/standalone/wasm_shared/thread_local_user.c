extern _Thread_local int value;

__attribute__((visibility("default"))) int use(void) { return value; }
