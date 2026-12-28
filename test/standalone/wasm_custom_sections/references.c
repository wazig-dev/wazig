extern int numbers[4];
int numbers[4] = {1, 2, 3, 4};

__attribute__((noinline)) int before(int i) {
    return numbers[i & 3] * 5;
}

__attribute__((noinline)) static int local(int i) {
    return numbers[i & 3] ^ 5;
}

__attribute__((noinline, export_name("target"))) int target(int i) {
    return before(i) + local(i + 1);
}

const char text[] = "the text";
__attribute__((export_name("get_text"))) const char *get_text(void) {
    return text;
}

// `check.zig` compares these with the module.
__asm__(".section .custom_section.references,\"\",@\n"
        ".int32 target\n"
        ".int32 target@FUNCINDEX\n"
        ".int32 local\n"
        ".int32 local@FUNCINDEX\n"
        ".int32 text+4\n"
        ".int32 .Lhere\n"
        ".Lhere:\n"
        ".ascii \"here\"\n");
