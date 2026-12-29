__attribute__((weak)) int hook(void) {
    return 1000;
}
int callHook(void) {
    return hook();
}