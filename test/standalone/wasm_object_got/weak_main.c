#include <stdint.h>

uintptr_t get_target(void);

int main(void) {
    int (*function)(void) = (int (*)(void))get_target();
    return function() != 2;
}
