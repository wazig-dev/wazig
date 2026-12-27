#include <stdint.h>

extern int missing;

__attribute__((export_name("missing_address"))) uintptr_t missing_address(void) {
    return (uintptr_t)&missing;
}
