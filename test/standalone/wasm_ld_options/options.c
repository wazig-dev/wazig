#define EXPORT(name) __attribute__((export_name(#name)))

static volatile int variable = 5;

__attribute__((visibility("hidden"))) int hidden(void) { return variable + 2; }

EXPORT(get) int get(void) { return variable; }
EXPORT(pages) int pages(void) { return (int)__builtin_wasm_memory_size(0); }
EXPORT(cannot_grow) int cannot_grow(void) { return __builtin_wasm_memory_grow(0, 1) == (__SIZE_TYPE__)-1; }
