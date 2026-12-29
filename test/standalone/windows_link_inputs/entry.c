// A program and its library both have this code.

#ifdef START
int hook(void) { return 2; }
int call_hook(void);
int start(void) { return call_hook(); }
#else
__attribute__((weak)) int hook(void) { return 1; }
int call_hook(void) { return hook(); }
#endif
