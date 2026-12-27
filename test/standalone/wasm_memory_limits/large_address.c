int data = 7;

__attribute__((export_name("check"))) int check(void) {
    return data;
}
