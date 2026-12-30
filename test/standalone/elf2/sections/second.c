#include <stdbool.h>
#include <stdint.h>

struct entry { unsigned long long id; char value; };

__attribute__((section("entries"), used)) static const struct entry more_entries[] = {{20, 1}, {30, 2}};
__attribute__((section("counters"), used)) static int counter = 20;
__attribute__((section("mixed"), used)) static const double number = 0.5;

// In position-independent output, the dynamic linker writes these addresses.
static int four(void) {
    return 4;
}
__attribute__((section("functions"), used)) static int (*const function)(void) = four;

extern int __start_counters[], __stop_counters[];
extern const char __start_missing[] __attribute__((weak)), __stop_missing[] __attribute__((weak));

int countersInC(void) {
    int sum = 0;
    for (const int *p = __start_counters; p != __stop_counters; p++) sum += *p;
    return sum;
}

bool isAligned(void) {
    const double *volatile pointer = &number; // otherwise, the compiler knows the result
    return (uintptr_t)pointer % _Alignof(double) == 0;
}

bool hasMissingSection(void) {
    return __start_missing || __stop_missing;
}