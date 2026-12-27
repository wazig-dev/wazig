#include <stdint.h>

extern int weak_data __attribute__((weak));
extern int weak_function(void) __attribute__((weak));

__attribute__((export_name("data_address"))) uintptr_t data_address(void) {
    return (uintptr_t)&weak_data;
}

__attribute__((export_name("function_address"))) uintptr_t function_address(void) {
    return (uintptr_t)&weak_function;
}

__attribute__((export_name("call_weak"))) int call_weak(void) {
    return weak_function();
}
