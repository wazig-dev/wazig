#include <stdio.h>

volatile int trace;

int main(void) {
    printf("constructors %d\n", trace);
}
