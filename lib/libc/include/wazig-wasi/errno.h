#ifndef __wazig_errno_h
#define __wazig_errno_h

#include_next <errno.h>

// wasi-libc declares `errno` as a `_Thread_local` variable for Preview 1 and 2, but wazig's libc
// defines it without thread-local storage. Full LTO rejects a program that mixes both, and other
// programs can access the wrong address.
#undef errno
#define errno (*__errno_location())

#endif
