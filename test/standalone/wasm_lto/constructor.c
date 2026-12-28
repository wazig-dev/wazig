#include <stdio.h>

#ifdef DEFINES
int DEFINES(void) { return 0; }
#endif
#ifdef NEEDS
int NEEDS(void);
#else
#define NEEDS() 0
#endif

__attribute__((constructor)) static void constructor(void) { printf("%d ", VALUE + NEEDS()); }
__attribute__((constructor(200))) static void early(void) { printf("early %d ", VALUE); }
