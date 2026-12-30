#include <stdio.h>

__attribute__((constructor(102))) static void with102(void) {
    printf("102 ");
}

__attribute__((constructor)) static void withoutPriority(void) {
    printf("second ");
}
