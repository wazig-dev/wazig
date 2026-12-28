#include <stdio.h>

__asm__(".globaltype shared_global, i32\n");

int get_global(void);

int main(void) {
    __asm__("local.get %0\n"
            "global.set shared_global"
            :
            : "r"(7));
    printf("global %d\n", get_global());
    return 0;
}
