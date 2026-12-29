#include <stdio.h>

// Nothing needs this file, or the definitions would be duplicates and there would be an undefined symbol.
int missing(void);

int inBoth(void) {
    return missing();
}
int onlyWeakUse(void) {
    return 4;
}
__attribute__((constructor)) static void init(void) {
    printf("second_unneeded.c\n");
}