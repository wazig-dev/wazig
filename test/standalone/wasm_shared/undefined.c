void missing(void);
__attribute__((visibility("default"))) void (*address(void))(void) { return missing; }
