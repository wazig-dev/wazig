// LLVM has bugs with these operations for WebAssembly, some only with SIMD. The compiler avoids them.
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#define NOINLINE __attribute__((noinline))

static int failures;

static void check(bool ok, const char *what) {
    if (!ok) {
        failures += 1;
        printf("wrong: %s\n", what);
    }
}

// The upper bits of the registers have a part of the first result.
typedef unsigned char u8x16 __attribute__((vector_size(16)));
typedef unsigned short u16x8 __attribute__((vector_size(16)));

NOINLINE static u8x16 clear_top_u8(u8x16 v, u8x16 n) {
    asm volatile("" : : : "memory");
    return (v << n) >> n;
}
NOINLINE static u16x8 clear_top_u16(u16x8 v, u16x8 n) {
    asm volatile("" : : : "memory");
    return (v << n) >> n;
}
NOINLINE static u8x16 shift_inserted(u8x16 v, unsigned x, u8x16 n) {
    v[0] = x;
    return v >> n;
}

static void shifts(void) {
    u8x16 a, n;
    u16x8 b, m;
    for (int i = 0; i < 16; i += 1) {
        a[i] = 251 - i * 7;
        n[i] = i % 8;
    }
    for (int i = 0; i < 8; i += 1) {
        b[i] = 65000 - i * 777;
        m[i] = i * 2 + 1;
    }
    u8x16 c = clear_top_u8(a, n);
    for (int i = 0; i < 16; i += 1) check(c[i] == (a[i] & (0xff >> n[i])), "u8 shifted to the left and right");
    u16x8 d = clear_top_u16(b, m);
    for (int i = 0; i < 8; i += 1) check(d[i] == (b[i] & (0xffff >> m[i])), "u16 shifted to the left and right");
    n[0] = 4;
    c = shift_inserted(a, 0x12345678, n);
    check(c[0] == 7 && c[1] == a[1] >> 1, "u8 inserted and shifted");
}

// The first element is the lowest bit.
#define MASK(T, len, Int) \
    typedef T T##x##len __attribute__((ext_vector_type(len))); \
    typedef bool T##x##len##_mask __attribute__((ext_vector_type(len))); \
    NOINLINE static Int equal_##T##x##len(T##x##len a, T##x##len b) { \
        T##x##len##_mask mask = __builtin_convertvector(a == b, T##x##len##_mask); \
        Int bits; \
        memcpy(&bits, &mask, sizeof(bits)); \
        return bits; \
    } \
    NOINLINE static bool any_##T##x##len(T##x##len a, T##x##len b) { \
        return __builtin_reduce_or(__builtin_convertvector(a == b, T##x##len##_mask)); \
    } \
    NOINLINE static bool read_##T##x##len##_mask(Int expected, ...) { \
        va_list ap; \
        va_start(ap, expected); \
        T##x##len##_mask mask = va_arg(ap, T##x##len##_mask); \
        bool ok = va_arg(ap, int) == 1000 && memcmp(&mask, &expected, sizeof(expected)) == 0; \
        va_end(ap); \
        return ok; \
    } \
    NOINLINE static bool pass_##T##x##len##_mask(T##x##len a, T##x##len b, Int expected) { \
        return read_##T##x##len##_mask(expected, __builtin_convertvector(a == b, T##x##len##_mask), 1000); \
    } \
    static void masks_##T##x##len(void) { \
        T##x##len a, b; \
        Int expected = 0; \
        for (int i = 0; i < len; i += 1) { \
            a[i] = i + 1; \
            b[i] = i % 3 == 0 || i > len - 5 ? i + 1 : 0; \
            if (i % 3 == 0 || i > len - 5) expected |= (Int)1 << i; \
        } \
        check(equal_##T##x##len(a, b) == expected, "mask of " #T "x" #len); \
        check(pass_##T##x##len##_mask(a, b, expected), "variadic mask of " #T "x" #len); \
        check(any_##T##x##len(a, b), "any of " #T "x" #len); \
        check(!any_##T##x##len(a, b - b), "none of " #T "x" #len); \
    }
typedef signed char i8;
MASK(i8, 32, unsigned)
MASK(i8, 64, unsigned long long)
MASK(i8, 128, unsigned __int128)
MASK(short, 32, unsigned)
MASK(int, 32, unsigned)
MASK(int, 64, unsigned long long)
MASK(double, 32, unsigned)

// The caller and the callee must agree on the size. Vectors with more than 16 bytes still go wrong,
// because Clang reads them with a larger alignment than the one that LLVM uses.
#define VARIADIC(T, len) \
    typedef T T##x##len##_arg __attribute__((ext_vector_type(len))); \
    NOINLINE static bool read_##T##x##len(int count, ...) { \
        va_list ap; \
        va_start(ap, count); \
        bool ok = true; \
        for (int i = 0; i < count; i += 1) { \
            T##x##len##_arg v = va_arg(ap, T##x##len##_arg); \
            for (int j = 0; j < len; j += 1) ok = ok && v[j] == (T)(i * 10 + j + 1); \
            ok = ok && va_arg(ap, int) == i + 1000; \
        } \
        va_end(ap); \
        return ok; \
    } \
    static void variadic_##T##x##len(void) { \
        T##x##len##_arg a, b; \
        for (int j = 0; j < len; j += 1) { \
            a[j] = j + 1; \
            b[j] = j + 11; \
        } \
        check(read_##T##x##len(2, a, 1000, b, 1001), "variadic " #T "x" #len); \
    }
typedef long long i64;
VARIADIC(i8, 2)
VARIADIC(i8, 3)
VARIADIC(i8, 4)
VARIADIC(i8, 8)
VARIADIC(i8, 9)
VARIADIC(i8, 16)
VARIADIC(short, 2)
VARIADIC(short, 8)
VARIADIC(int, 1)
VARIADIC(int, 2)
VARIADIC(int, 4)
VARIADIC(i64, 1)
VARIADIC(float, 1)
VARIADIC(float, 2)
VARIADIC(float, 3)
VARIADIC(double, 1)
VARIADIC(double, 2)

int main(void) {
    shifts();
    masks_i8x32();
    masks_i8x64();
    masks_i8x128();
    masks_shortx32();
    masks_intx32();
    masks_intx64();
    masks_doublex32();
    variadic_i8x2();
    variadic_i8x3();
    variadic_i8x4();
    variadic_i8x8();
    variadic_i8x9();
    variadic_i8x16();
    variadic_shortx2();
    variadic_shortx8();
    variadic_intx1();
    variadic_intx2();
    variadic_intx4();
    variadic_i64x1();
    variadic_floatx1();
    variadic_floatx2();
    variadic_floatx3();
    variadic_doublex1();
    variadic_doublex2();
    if (failures == 0) puts("ok");
    return failures != 0;
}
