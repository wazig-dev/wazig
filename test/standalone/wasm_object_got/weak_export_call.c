extern int opt(void) __attribute__((weak));

__attribute__((export_name("opt"))) int call_opt(void) {
    return opt ? opt() : 0;
}
