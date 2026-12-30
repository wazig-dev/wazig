// Calls functions of libc. There is so much other code that the PLT is not where the linker first put it.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define FUNCTION(n) __attribute__((noinline)) unsigned function##n(unsigned x) { \
    volatile unsigned y[4] = {x, n, 2, 3}; \
    for (int i = 0; i < 100; i++) y[i & 3] += y[(i + 1) & 3] * n; \
    return y[0] ^ y[1] ^ y[2] ^ y[3]; \
}
#define TEN(n) FUNCTION(n##0) FUNCTION(n##1) FUNCTION(n##2) FUNCTION(n##3) FUNCTION(n##4) \
    FUNCTION(n##5) FUNCTION(n##6) FUNCTION(n##7) FUNCTION(n##8) FUNCTION(n##9)
#define HUNDRED(n) TEN(n##0) TEN(n##1) TEN(n##2) TEN(n##3) TEN(n##4) TEN(n##5) TEN(n##6) TEN(n##7) TEN(n##8) TEN(n##9)
HUNDRED(1) HUNDRED(2) HUNDRED(3)

int main(int argc, char **argv) {
    char buffer[64];
    snprintf(buffer, sizeof(buffer), "%d %s", atoi("42"), strchr("a=b", '='));
    puts(buffer);
    return getpid() <= 0 || strtol(argv[0], NULL, 10) + strlen(buffer) == function100(argc) + function399(argc);
}