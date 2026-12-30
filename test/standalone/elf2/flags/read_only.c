// Compiled without `-fPIC`, so that the constant pointer is in a read-only section.

extern int numbers[];

__attribute__((section("pointers"), used)) static int *const pointer = &numbers[0];
__attribute__((section("code"), used)) static const int number_in_code = 3;

__asm__(".section zeros, \"aw\", @nobits\n"
        ".zero 8\n"
        ".section without_flags\n"
        ".quad numbers\n"
        ".text\n");