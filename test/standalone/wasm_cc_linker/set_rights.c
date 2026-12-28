#include <wasi/api.h>

int main(void) {
    return __wasi_fd_fdstat_set_rights(0, 0, 0);
}
