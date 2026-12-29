#define EXPORT __attribute__((visibility("default")))

EXPORT unsigned counter = 40;
EXPORT unsigned next(void) { return ++counter; }
