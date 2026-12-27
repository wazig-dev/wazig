#include <stdint.h>

extern int external_data;
extern int external_function(int);

int use_data(void) {
    return external_data;
}

uintptr_t function_address(void) {
    return (uintptr_t)&external_function;
}
