extern int order[4];
extern int order_len;

// With -fcommon, the object file has common symbols, which the linker merges with those of the program.
int common;
double only_in_object[3];

__attribute__((constructor)) static void withoutPriority(void) {
    order[order_len++] = 2;
}

__attribute__((constructor(101))) static void withPriority(void) {
    order[order_len++] = 1;
}

int *commonInObject(void) {
    only_in_object[2] += 1;
    return &common;
}
