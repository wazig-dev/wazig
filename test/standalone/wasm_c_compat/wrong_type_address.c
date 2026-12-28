#include <stdio.h>

char read(void);

void *volatile address = (void *)read;

int main(void) {
    puts(address ? "ok" : "null");
    return 0;
}
