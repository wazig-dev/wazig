#include "trace.h"

__attribute__((weak)) int who(void) {
    return 2;
}

void use_second(void) {}

__attribute__((constructor)) static void init(void) {
    trace = trace * 10 + 2;
}
