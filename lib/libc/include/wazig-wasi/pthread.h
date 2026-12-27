#ifndef __wazig_pthread_h
#define __wazig_pthread_h

#include <wasi/version.h>

#ifdef __wasip3__

// Programs for Preview 3 can have threads, so `_WASI_STRICT_PTHREAD` must not hide the functions.
#ifndef _REENTRANT
#define _REENTRANT
#define __wazig_reentrant
#endif

// With this macro, wasi-libc declares scheduling functions that wazig does not have.
#ifdef __wasi_cooperative_threads__
#undef __wasi_cooperative_threads__
#define __wazig_cooperative_threads
#endif

#endif

#include_next <pthread.h>

#ifdef __wazig_reentrant
#undef __wazig_reentrant
#undef _REENTRANT
#endif

#ifdef __wazig_cooperative_threads
#undef __wazig_cooperative_threads
#define __wasi_cooperative_threads__ 1
#endif

#ifdef __wasip3__
#ifdef __cplusplus
extern "C" {
#endif

_Noreturn void pthread_exit(void *);

#ifdef __cplusplus
}
#endif
#endif

#endif
