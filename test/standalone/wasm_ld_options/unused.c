int unused;
void not_defined(void);
// If this file was linked, it would run, and the function would be missing.
__attribute__((constructor)) static void initialize(void) { not_defined(); }
