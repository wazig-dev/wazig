__asm__(
    ".globaltype host_global, i32\n"
    ".import_module host_global, host\n"
    ".import_name host_global, host_global\n");

__attribute__((export_name("increase"))) void increase(void) {
    __asm__("global.get host_global\n"
            "i32.const 1\n"
            "i32.add\n"
            "global.set host_global");
}
