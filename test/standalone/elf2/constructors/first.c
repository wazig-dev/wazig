#include <stdio.h>

__attribute__((constructor(103))) static void with103(void) {
    printf("103 ");
}

__attribute__((constructor)) static void withoutPriority(void) {
    printf("first ");
}
