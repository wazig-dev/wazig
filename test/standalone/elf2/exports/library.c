int cFunction(void) {
    return 3;
}
int c_variable = 4;
const int c_constant = 5;
__thread int c_threadlocal = 6;

__attribute__((weak)) int cWeak(void) {
    return 7;
}

__attribute__((visibility("protected"))) int cProtected(void) {
    return 8;
}

__attribute__((visibility("hidden"))) const char *cHidden(void) {
    return "only for a hidden function";
}
