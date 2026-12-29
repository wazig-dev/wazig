int missing(void);
int unused(void) {
    return missing();
}
int foo(void) {
    return -1;
}