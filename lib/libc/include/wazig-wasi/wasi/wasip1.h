#ifndef __wazig_wasip1_h
#define __wazig_wasip1_h

#include <stddef.h>
#include <stdint.h>
#include <wasi/version.h>

// wasi-libc only declares these functions for Preview 1 on wasm32. wazig has them on every version,
// and on wasm64.
#ifndef __wasip1__
#define __wasip1__
#define __wazig_not_wasip1
#endif

// Everything except for these assertions fits wasm64.
#ifdef __wasm64__
#define __wasm32__
#pragma push_macro("_Static_assert")
#undef _Static_assert
#define _Static_assert(...)
#endif

#include_next <wasi/wasip1.h>

#ifdef __wasm64__
#undef __wasm32__
#undef _Static_assert
#pragma pop_macro("_Static_assert")
#endif

#ifdef __wazig_not_wasip1
#undef __wasip1__
#undef __wazig_not_wasip1
#endif

#endif
