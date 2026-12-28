// The `MSG_` constants have other values on Preview 2 than the flags of the WASI function.
#include <errno.h>
#include <stdio.h>
#include <sys/socket.h>
#include <wasi/api.h>

static int received_flags = -1;

// Replaces the WASI function that `recv` calls. This is the name that Zig gives to its import.
int sock_recv(int fd, const void *data, size_t data_len, int flags, size_t *received_len, unsigned short *out_flags)
    __asm__("sock_recv|wasi_snapshot_preview1");

int sock_recv(int fd, const void *data, size_t data_len, int flags, size_t *received_len, unsigned short *out_flags) {
    received_flags = flags;
    *received_len = 0;
    *out_flags = 0;
    return 0;
}

static int flags_of(int flags) {
    char byte;
    received_flags = -1;
    return recv(3, &byte, 1, flags) == 0 ? received_flags : -1;
}

int main(void) {
    if (flags_of(0) != 0) return 1;
    if (flags_of(MSG_PEEK) != __WASI_RIFLAGS_RECV_PEEK) return 2;
    if (flags_of(MSG_WAITALL) != __WASI_RIFLAGS_RECV_WAITALL) return 3;
    if (flags_of(MSG_PEEK | MSG_WAITALL) != (__WASI_RIFLAGS_RECV_PEEK | __WASI_RIFLAGS_RECV_WAITALL)) return 4;
    errno = 0;
    if (flags_of(0x1000) != -1 || errno != EOPNOTSUPP) return 5;
    puts("ok");
    return 0;
}
