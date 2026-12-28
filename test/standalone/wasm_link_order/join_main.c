#include <stdio.h>

int name(int);
int call_static(int);
extern const int relative;

int main(void) {
    printf("%d %d %d\n", name(1), call_static(1), *(int *)((char *)&relative + relative));
    return 0;
}
