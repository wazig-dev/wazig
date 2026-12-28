#include "trace.h"

// Takes much longer to compile than the other files, and still comes first.
#define X4(x) x, x, x, x
static const int slow[] = {X4(X4(X4(X4(X4(X4(X4(X4(X4(0)))))))))};

__attribute__((weak)) int who(void) {
    return slow[1] + 1;
}

__attribute__((constructor)) static void init(void) {
    trace = trace * 10 + 1;
}
