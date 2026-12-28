__asm__(".globaltype shared_global, i32\n"
        ".globl shared_global\n"
        "shared_global:\n");

int get_global(void) {
    int value;
    __asm__("global.get shared_global\n"
            "local.set %0"
            : "=r"(value));
    return value;
}
