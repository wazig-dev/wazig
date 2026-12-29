#include <stdio.h>

int inBoth(void);
int inSecond(void);
__attribute__((weak)) int onlyWeakUse(void);

// With -fcommon, these are definitions which the linker merges with others.
int common;
int commonAndStrong;
int commonAndWeak;
extern double commonInSecond[4];

int main(void) {
    common += 1;
    commonInSecond[3] += 0.5;
    printf("%d %d %d\n", inBoth(), inSecond(), onlyWeakUse != 0);
    printf("%d %d %d %g\n", common, commonAndStrong, commonAndWeak, commonInSecond[3]);
    return 0;
}