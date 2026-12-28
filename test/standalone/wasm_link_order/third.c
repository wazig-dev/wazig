#include <stdio.h>
#include "trace.h"

volatile int trace;

__attribute__((constructor)) static void init(void) {
    trace = trace * 10 + 3;
}

int main(void) {
    use_second();
    printf("constructors %d, weak function %d\n", trace, who());
}
