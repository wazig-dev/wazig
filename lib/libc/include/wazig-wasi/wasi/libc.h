#ifndef __wazig_wasi_libc_h
#define __wazig_wasi_libc_h

#include_next <wasi/libc.h>

#ifdef __cplusplus
extern "C" {
#endif

// wasi-libc does not have these on every version.
int __wasilibc_register_preopened_fd(int fd, const char *prefix);
int __wasilibc_fd_renumber(int fd, int newfd)
    __attribute__((__warn_unused_result__));

#ifdef __cplusplus
}
#endif

#endif