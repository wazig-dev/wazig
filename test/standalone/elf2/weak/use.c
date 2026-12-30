int weak_c_function(void) __attribute__((weak));
int needsDefinitions(void);

int cFunction(void) {
#ifdef HAS_LIBRARY
    needsDefinitions();
#endif
    return weak_c_function ? weak_c_function() : -1;
}
