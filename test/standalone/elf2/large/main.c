#include <stdio.h>

char zeros[600000000];
int number = 5;

int main(void) {
    zeros[sizeof(zeros) - 1] = 2;
    printf("%d %d\n", zeros[0], zeros[sizeof(zeros) - 1] + number);
    return 0;
}
