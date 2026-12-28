// Always compiled for Preview 2, and like the objects of other WASI toolchains, where `errno` is a
// variable and not a function call.
#include <fcntl.h>

extern _Thread_local int errno;

int open_missing_file(void) {
    errno = 0;
    return open("/files/missing", O_RDONLY) == -1 ? errno : -1;
}
