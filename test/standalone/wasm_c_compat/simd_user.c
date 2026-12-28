#include <stdio.h>

int add_lanes(int x);

int main(int argc, char **argv) {
    printf("simd %d\n", add_lanes(argc + 1) + (argc == 1));
    return 0;
}
