__attribute__((export_name("wait_for_flag"))) int wait_for_flag(volatile int *flag) {
    int turns = 0;
    while (!*flag) turns++;
    return turns;
}

__attribute__((export_name("load_twice"))) int load_twice(volatile int *p) {
    int first = *p;
    int second = *p;
    return first * 100 + second;
}

__attribute__((export_name("store_three"))) void store_three(volatile int *p) {
    p[0] = 1;
    p[0] = 2;
    p[1] = 3;
}