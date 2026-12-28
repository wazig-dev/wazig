#ifndef __wasi_api_h
#define __wasi_api_h

#include <wasi/version.h>

// wasi-libc only includes the header of the version that it is built for. wazig has the functions of
// Preview 1 on every version, and none of those that wasi-libc generates for Preview 3.
#include <wasi/wasip1.h>

#ifdef __wasip2__
#include <wasi/wasip2.h>
#endif

#endif