#include <stdio.h>

extern const int pointer;

int main(void) {
    printf("relative %d\n", *(const int *)((const char *)&pointer + pointer));
    return 0;
}
