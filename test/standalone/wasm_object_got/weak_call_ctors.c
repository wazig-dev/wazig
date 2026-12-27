extern void __wasm_call_ctors(void) __attribute__((weak));

__attribute__((export_name("check"))) int check(void) {
    if (!__wasm_call_ctors) return 1;
    __wasm_call_ctors();
    return 0;
}
