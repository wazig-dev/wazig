// The output has `pick` of trap.c instead of this one, whose instructions are at other places.
__attribute__((weak)) int pick(int i) {
    return i * 3 + 1;
}

__asm__(".section .debug_references,\"\",@\n"
        ".int32 pick\n"
        ".int32 pick@FUNCINDEX\n");
