int add(int a, int b) {
    return a + b;
}

__attribute__((export_name("add"))) int wasm_add(int a, int b) {
    return add(a, b) * 100;
}

__attribute__((export_name("static_api"))) static int static_impl(void) {
    return 23;
}
