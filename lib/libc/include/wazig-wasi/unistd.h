#ifndef __wazig_unistd_h
#define __wazig_unistd_h

#include <wasi/version.h>

// Programs for Preview 3 can have threads, so `_WASI_STRICT_PTHREAD` must not hide that.
#if defined(__wasip3__) && !defined(_REENTRANT)
#define _REENTRANT
#define __wazig_reentrant
#endif

#include_next <unistd.h>

#ifdef __wazig_reentrant
#undef __wazig_reentrant
#undef _REENTRANT
#endif

// wasi-libc defines this with `__wasi_cooperative_threads__`, but wazig has no semaphores.
#undef _POSIX_SEMAPHORES

#endif
