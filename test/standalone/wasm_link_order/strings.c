#include <stdio.h>
#include <string.h>

#ifdef MAIN
const char *message(void);
const char *prefix(void);

int main(void) {
    const char *string = "memory";
    const char *volatile end = string + strlen(string);
    printf("%d %d %s\n", string == message() + strlen("out of "), end - string == 6, prefix());
    return 0;
}
#else
const char *message(void) { return "out of memory"; }
const char *prefix(void) { return "out"; }
#endif
