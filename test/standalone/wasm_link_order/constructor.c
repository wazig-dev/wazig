extern volatile int trace;

// Nothing refers to this file.
__attribute__((constructor)) void init_constructor(void) {
    trace = trace * 10 + 4;
}
