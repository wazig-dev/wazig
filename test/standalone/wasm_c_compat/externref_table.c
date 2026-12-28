#include <stdio.h>

static __externref_t table[0];

int main(void) {
    __builtin_wasm_table_grow(table, __builtin_wasm_ref_null_extern(), 3);
    printf("table %d\n", (int)__builtin_wasm_table_size(table));
    return 0;
}
