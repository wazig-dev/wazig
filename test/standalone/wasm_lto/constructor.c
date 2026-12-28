#include <stdio.h>

__attribute__((constructor)) static void constructor(void) { printf("%d ", VALUE); }
__attribute__((constructor(200))) static void early(void) { printf("early %d ", VALUE); }
