#include <stdint.h>

int external_data = 7;

int external_function(int x) {
    return x * 3;
}

int use_data(void);
uintptr_t function_address(void);

int main(void) {
    int (*function)(int) = (int (*)(int))function_address();
    return use_data() != 7 || function(5) != 15;
}
