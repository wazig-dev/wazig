#ifndef __wazig_stdint_h
#define __wazig_stdint_h

#include_next <stdint.h>

// wasi-libc assumes that `int64_t` is `long` if pointers have 64 bits. On wasm64 it is `long long`,
// and only the types that are as wide as a pointer are `long`.
#ifdef __wasm64__

#undef INT64_MIN
#undef INT64_MAX
#undef UINT64_MAX
#define INT64_MIN (-1 - 0x7fffffffffffffffLL)
#define INT64_MAX (0x7fffffffffffffffLL)
#define UINT64_MAX (0xffffffffffffffffULL)

#undef INTPTR_MIN
#undef INTPTR_MAX
#undef UINTPTR_MAX
#define INTPTR_MIN (-1 - 0x7fffffffffffffffL)
#define INTPTR_MAX (0x7fffffffffffffffL)
#define UINTPTR_MAX (0xffffffffffffffffUL)

#undef PTRDIFF_MIN
#undef PTRDIFF_MAX
#undef SIZE_MAX
#define PTRDIFF_MIN INTPTR_MIN
#define PTRDIFF_MAX INTPTR_MAX
#define SIZE_MAX UINTPTR_MAX

#undef INT64_C
#undef UINT64_C
#undef INTMAX_C
#undef UINTMAX_C
#define INT64_C(c) c##LL
#define UINT64_C(c) c##ULL
#define INTMAX_C(c) c##LL
#define UINTMAX_C(c) c##ULL

#endif

#endif