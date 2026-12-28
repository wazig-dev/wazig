#define EXPORT(name) __attribute__((export_name(#name)))
extern char __wasm_first_page_end[];

EXPORT(first_page_end) int first_page_end(void) { return (int)__wasm_first_page_end; }
EXPORT(grow_by_one) int grow_by_one(void) {
    __SIZE_TYPE__ old = __builtin_wasm_memory_grow(0, 1);
    return old >= 65536 && __builtin_wasm_memory_size(0) == old + 1;
}
