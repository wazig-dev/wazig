// Always compiled for Preview 2, where `errno` is a variable and not a function call.
#include <errno.h>
#include <fcntl.h>

int open_missing_file(void) {
    errno = 0;
    return open("/files/missing", O_RDONLY) == -1 ? errno : -1;
}
