static int trap;

// The linker calls this at the end of each export.
void __wasm_call_dtors(void) {
    if (trap) __builtin_trap();
}

__attribute__((export_name("trap_in_destructor"))) int trap_in_destructor(void) {
    trap = 1;
    return 0;
}
