volatile int initialized;

__attribute__((weak, constructor)) void initialize(void) { initialized = 1; }

int main(void) { return 0; }
