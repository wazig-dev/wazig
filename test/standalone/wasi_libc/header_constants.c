// `PREVIEW` is the version of WASI that this is compiled for.

#if PREVIEW == 3
#define _WASI_STRICT_PTHREAD 1
#endif

// This comes first, because its constants must not depend on other headers.
#include <sys/socket.h>

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <poll.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>
#include <wasi/api.h>
#include <wasi/libc.h>
#include <wasi/version.h>

#if defined(__wasip1__) != (PREVIEW == 1) || defined(__wasip2__) != (PREVIEW == 2) || defined(__wasip3__) != (PREVIEW == 3)
#error "wrong WASI version"
#endif

// CPython does not compile without these.
#if __wasi_sdk_major__ != 34
#error "wrong WASI SDK version"
#endif
_Static_assert(__builtin_strcmp(__wasi_sdk_version__, "34.0") == 0, "__wasi_sdk_version__");

// Programs use these if they are defined, but wazig does not support them.
#if defined(SO_BROADCAST) || defined(SO_LINGER) || defined(SO_REUSEPORT) || defined(F_DUPFD) || defined(F_DUPFD_CLOEXEC) || defined(_POSIX_SEMAPHORES)
#error "unsupported feature"
#endif

_Static_assert(POLLPRI == 0x0200, "POLLPRI");

#define HAS_TYPE(function, ...) \
    _Static_assert(__builtin_types_compatible_p(__typeof__(function), __VA_ARGS__), #function)

#if PREVIEW == 1
_Static_assert(MSG_PEEK == 1 && MSG_WAITALL == 2 && MSG_TRUNC == 1, "MSG");
#else
#include <netdb.h>
_Static_assert(MSG_PEEK == 0x0002 && MSG_WAITALL == 0x0100 && MSG_TRUNC == 0x0020, "MSG");
_Static_assert(MSG_DONTWAIT == 0x0040 && MSG_NOSIGNAL == 0x4000, "MSG");
_Static_assert(SO_REUSEADDR == 2 && SO_ERROR == 4 && SO_KEEPALIVE == 9, "SO");
_Static_assert(SO_RCVTIMEO == (sizeof(long) == 4 ? 66 : 20) && SO_SNDTIMEO == (sizeof(long) == 4 ? 67 : 21), "SO");
HAS_TYPE(socket, int(int, int, int));
HAS_TYPE(bind, int(int, const struct sockaddr *, socklen_t));
HAS_TYPE(listen, int(int, int));
HAS_TYPE(connect, int(int, const struct sockaddr *, socklen_t));
HAS_TYPE(setsockopt, int(int, int, int, const void *, socklen_t));
HAS_TYPE(freeaddrinfo, void(struct addrinfo *));
HAS_TYPE(sendmsg, ssize_t(int, const struct msghdr *, int));
HAS_TYPE(recvmsg, ssize_t(int, struct msghdr *, int));
#endif

#if PREVIEW == 3
#if !defined(_POSIX_THREADS) || defined(pthread_create) || _WASI_STRICT_PTHREAD != 1 || !defined(__wasi_cooperative_threads__)
#error "threads"
#endif
HAS_TYPE(pthread_exit, void(void *));
#endif

HAS_TYPE(__wasilibc_fd_renumber, int(int, int));
HAS_TYPE(__wasilibc_register_preopened_fd, int(int, const char *));

// The functions of Preview 1 are available on every version.
HAS_TYPE(__wasi_fd_close, __wasi_errno_t(__wasi_fd_t));
_Static_assert(sizeof(__wasi_size_t) == sizeof(void *), "__wasi_size_t");
_Static_assert(sizeof(__wasi_iovec_t) == 2 * sizeof(void *), "__wasi_iovec_t");
_Static_assert(sizeof(__wasi_prestat_t) == 2 * sizeof(void *), "__wasi_prestat_t");
#if defined(__wasm32__) == defined(__wasm64__)
#error "wrong architecture"
#endif

#define VALUE_HAS_TYPE(value, type) _Static_assert(_Generic((value), type: 1, default: 0), #value)
VALUE_HAS_TYPE(INT64_MIN, int64_t);
VALUE_HAS_TYPE(INT64_MAX, int64_t);
VALUE_HAS_TYPE(UINT64_MAX, uint64_t);
VALUE_HAS_TYPE(INT64_C(1), int64_t);
VALUE_HAS_TYPE(UINT64_C(1), uint64_t);
VALUE_HAS_TYPE(INTMAX_MAX, intmax_t);
VALUE_HAS_TYPE(INTMAX_C(1), intmax_t);
VALUE_HAS_TYPE(UINTMAX_C(1), uintmax_t);
#ifdef __wasm64__
VALUE_HAS_TYPE(INTPTR_MIN, intptr_t);
VALUE_HAS_TYPE(INTPTR_MAX, intptr_t);
VALUE_HAS_TYPE(UINTPTR_MAX, uintptr_t);
VALUE_HAS_TYPE(PTRDIFF_MIN, ptrdiff_t);
VALUE_HAS_TYPE(PTRDIFF_MAX, ptrdiff_t);
VALUE_HAS_TYPE(SIZE_MAX, size_t);
#endif
#pragma clang diagnostic error "-Wformat"
int scan(const char *text, int_fast16_t *a, uint_fast16_t *b) {
    return sscanf(text, "%" SCNdFAST16 "%" SCNxFAST16, a, b);
}

_Static_assert(SIZE_MAX == (size_t)-1 && PTRDIFF_MAX == (ptrdiff_t)(SIZE_MAX / 2), "sizes");
