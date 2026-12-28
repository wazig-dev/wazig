_Thread_local int first = 1;
_Thread_local int second = 2;

__attribute__((export_name("second_offset"))) int second_offset(void) {
    first += 1;
    return (char *)&second - (char *)__builtin_wasm_tls_base();
}
