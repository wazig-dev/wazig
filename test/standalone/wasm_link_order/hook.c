// Zig code defines it, which the linker has to know when it links the constructor.
__attribute__((weak)) void hook(void);

__attribute__((constructor)) static void run_hook(void) {
    if (hook) hook();
}
