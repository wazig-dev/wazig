// With link-time optimization, LLVM optimizes musl's C files, wazig's part of the libc and the program together.

#include <math.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__i386__) || defined(__x86_64__)
typedef __float128 quad;
#else
typedef long double quad;
#endif

struct numbers {
    int first, second;
};

// For lto.zig. On 32-bit CPUs, this returns the result in memory.
__attribute__((noinline)) quad add(struct numbers *numbers) {
    int sum = numbers->first + numbers->second;
    numbers->second = 0;
    return sum;
}

typedef float floats __attribute__((vector_size(16)));
typedef short shorts __attribute__((vector_size(8)));
typedef long long longs __attribute__((vector_size(128)));

struct mixed {
    double number;
    int integer;
};

// For lto.zig. On some CPUs, one of the structs only gets the last registers if no register has the address of the
// result.
#define RETURN_SUM(name, type) \
    __attribute__((noinline)) type name(long a, long b, long c, long d, long e, struct mixed first, long f, \
                                        struct mixed second) { \
        return (type){a + b + c + d + e + f + first.number + 10 * first.integer + 100 * second.number + \
                      1000 * second.integer}; \
    }

RETURN_SUM(sum_floats, floats)
RETURN_SUM(sum_shorts, shorts)
RETURN_SUM(sum_longs, longs)
RETURN_SUM(sum_quad, quad)

static jmp_buf buffer;

int main(void) {
    // On most CPUs, these two also save registers for floats.
    int count = setjmp(buffer);
    if (count < 3) longjmp(buffer, count + 1);

    double number;
    long double long_number;
    char text[64];
    if (strtod("3.25", NULL) != 3.25 || strtold("-2.5e3", NULL) != -2500) return 1;
    if (sscanf("0.125 1e10", "%lf %Lf", &number, &long_number) != 2 || number != 0.125 || long_number != 1e10) return 2;
    snprintf(text, sizeof(text), "%.3f %.2Lf %s", sqrt(number * 8), sqrtl(long_number), "end");
    return strcmp(text, "1.000 100000.00 end") ? 3 : 0;
}
