// The linker removes this one.
int removed(int i) {
    return i * 3;
}

__attribute__((noinline)) int pick(int i) {
    if (i > 2) __builtin_trap();
    return i;
}

static inline int inlined(int i) {
    return pick(i + 3) * 2;
}

__attribute__((export_name("run"))) int run(int i) {
    return inlined(i) + 1;
}

// `check.zig` compares this with the module.
__asm__(".section .debug_references,\"\",@\n"
        ".int32 removed\n"
        ".int32 pick\n"
        ".int32 pick@FUNCINDEX\n");
