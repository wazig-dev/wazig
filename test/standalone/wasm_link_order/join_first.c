int original(int i) {
    return i + 1;
}
int name(int i) __attribute__((alias("original")));

// The position of the value, counted from this variable.
int value = 5;
extern const int relative;
__asm__(".section .rodata.relative,\"\",@\n"
        ".globl relative\n"
        ".type relative,@object\n"
        ".size relative, 4\n"
        "relative:\n"
        ".int32 value-relative\n");
