extern int dd;

__attribute__((export_name("get"))) int get(void) {
    return dd;
}
