extern volatile int trace;

// Nothing refers to this file, and archives do not have it in their symbol table.
__attribute__((constructor)) static void init(void) {
    trace = trace * 10 + 4;
}
