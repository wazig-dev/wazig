#include <stdio.h>

int next(void);

// Each file has a copy of the variable and of its constructor.
inline int number = next();

#ifdef MAIN
int main(void) {
    printf("%d %d\n", number, next());
    return 0;
}
#else
static int calls;

int next(void) { return ++calls; }
#endif
