#include <stdio.h>

typedef _Bool Vector __attribute__((ext_vector_type(8)));

// Clang has this vector as an integer in memory, and wrote bitcode that LLVM could not read.
__attribute__((noinline)) static Vector elements(int shift) {
    Vector vec = 0;
    for (int i = 0; i < 8; i++) vec[i] = (i + shift) % 3 == 0;
    return vec;
}

int main(int argc, char **argv) {
    const Vector vec = elements(argc - 1);
    for (int i = 0; i < 8; i++) printf("%d", vec[i]);
    printf("\n");
    return 0;
}
