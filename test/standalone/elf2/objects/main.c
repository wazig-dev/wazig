#include <stdio.h>

int order[4];
int order_len;
int common;

int *commonInObject(void);
int addInZig(int a, int b);

int main(void) {
    common = 5;
    printf("order %d %d, common %d, sum %d\n", order[0], order[1], *commonInObject(), addInZig(3, 4));
    return 0;
}
