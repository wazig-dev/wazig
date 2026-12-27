#ifndef __wazig_header_inttypes_h
#define __wazig_header_inttypes_h

#include_next <__header_inttypes.h>

// wasi-libc uses the formats of Clang's `int_fast16_t`, which has 16 bits, but its own type has 32.
#undef PRIdFAST16
#define PRIdFAST16 PRId32
#undef PRIiFAST16
#define PRIiFAST16 PRIi32
#undef PRIoFAST16
#define PRIoFAST16 PRIo32
#undef PRIuFAST16
#define PRIuFAST16 PRIu32
#undef PRIxFAST16
#define PRIxFAST16 PRIx32
#undef PRIXFAST16
#define PRIXFAST16 PRIX32
#undef SCNdFAST16
#define SCNdFAST16 SCNd32
#undef SCNiFAST16
#define SCNiFAST16 SCNi32
#undef SCNoFAST16
#define SCNoFAST16 SCNo32
#undef SCNuFAST16
#define SCNuFAST16 SCNu32
#undef SCNxFAST16
#define SCNxFAST16 SCNx32

#endif
