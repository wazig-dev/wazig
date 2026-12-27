extern int ext_d;

__attribute__((export_name("get_ext_d"))) int get_ext_d(void) {
    return ext_d;
}
