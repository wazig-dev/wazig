int add(int a, int b) {
    return a + b;
}

__attribute__((export_name("add"))) int wasm_add(int a, int b) {
    return add(a, b) * 100;
}
