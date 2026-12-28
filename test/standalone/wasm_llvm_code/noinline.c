__attribute__((noinline)) int third(int n) {
    return n * 3;
}

__attribute__((noinline)) int second(int n) {
    return third(n) + 1;
}

__attribute__((export_name("first"))) int first(int n) {
    return second(n) + 2;
}