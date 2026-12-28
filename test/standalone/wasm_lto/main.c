#include <stdio.h>

int value(void);
extern int data;
__attribute__((weak)) int maybe(void);

int main(void) {
    printf("%d %d %d\n", value(), data, maybe ? maybe() : 0);
    return 0;
}
