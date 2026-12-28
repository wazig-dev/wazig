extern int __dso_handle;
__attribute__((export_name("check"))) int check(void) { return __dso_handle; }
