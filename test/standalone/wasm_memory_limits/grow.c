#include <stdlib.h>
#include <string.h>

int main(void) {
    const size_t size = 64 * 1024 * 1024;
    unsigned char *p = malloc(size);
    if (p == NULL) return 1;
    memset(p, 0x5a, size);
    return p[0] != 0x5a || p[size - 1] != 0x5a;
}
