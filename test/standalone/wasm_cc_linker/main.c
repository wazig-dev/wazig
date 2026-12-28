#include <stdio.h>

int add(int a, int b);

int main(void) {
    return printf("%d\n", add(2, 3)) != 2;
}
