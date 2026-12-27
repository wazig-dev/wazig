#include <stdint.h>

int external_data = 7;

int external_function(int x) {
    return x * 3;
}

int use_data(void);
uintptr_t function_address(void);
int mutable_pic_value(void);
int immutable_pic_value(void);

int main(void) {
    int (*function)(int) = (int (*)(int))function_address();
    return use_data() != 7 || function(5) != 15 || mutable_pic_value() != 13 || immutable_pic_value() != 29;
}
