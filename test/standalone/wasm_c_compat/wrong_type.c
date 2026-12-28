#include <stdio.h>

char read(void);

int main(int argc, char **argv) {
    if (argc > 1) return read();
    puts("not called");
    return 0;
}
