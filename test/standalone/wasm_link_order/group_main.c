#include <stdio.h>

int first(void);
int second(void);
extern int pick_value;

static int constructors;

void count(void) { constructors = constructors * 10 + 1; }
void elsewhere(void) { constructors = constructors * 10 + 2; }

int main(void) {
    printf("%d %d %d, constructors %d\n", first(), second(), pick_value, constructors);
    return 0;
}
