#ifdef TABLES
#define IMPORT(name) \
    ".tabletype " name ", externref\n.import_module " name ", env\n.import_name " name ", import\n"
#define GET "table.size "
#else
#define IMPORT(name) \
    ".globaltype " name ", i32, immutable\n.import_module " name ", env\n.import_name " name ", import\n"
#define GET "global.get "
#endif

__asm__(IMPORT("first") IMPORT("second"));

__attribute__((export_name("get"))) int get(void) {
    int result;
    __asm__(GET "first\n" GET "second\ni32.add\nlocal.set %0" : "=r"(result));
    return result;
}
