__attribute__((export_name("memcpy"))) int exported_memcpy(int value) {
    return value + 1;
}
