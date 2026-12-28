// Not the `name` of join_first.c.
__attribute__((used, noinline)) static int name(int i) {
    return i * 10;
}

int call_static(int i) {
    return name(i);
}
