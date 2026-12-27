__attribute__((import_module("env"), import_name("g_missing"))) int host_call(void);

int use_import(void) {
    return host_call();
}
