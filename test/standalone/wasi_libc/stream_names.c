// Each file imports the functions for streams and futures with one of the names that they can have, so
// the program has both, and libc also uses some of them. A stream works with functions of both names.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define FUNCTION "[method]descriptor.read-via-stream"
#define TYPES "wasi:filesystem/types@0.3.0"

#ifdef WIT_BINDGEN
#define NAME(name) wit_bindgen_##name
#define IMPORT(type, index, op) \
    __attribute__((import_module(TYPES), import_name("[" type "-" op "-" index "]" FUNCTION)))
#define IMPORT_ASYNC(type, index, op) \
    __attribute__((import_module(TYPES), import_name("[async-lower][" type "-" op "-" index "]" FUNCTION)))
#else
#define NAME(name) name
#define IMPORT(type, index, op) \
    __attribute__((import_module("[" type "]" TYPES "#" FUNCTION "#" index), import_name(op)))
#define IMPORT_ASYNC(type, index, op) IMPORT(type, index, op "-async")
#endif

struct functions {
    uint64_t (*new)(void);
    size_t (*stream_read)(int32_t, void *, size_t);
    size_t (*stream_read_async)(int32_t, void *, size_t);
    size_t (*stream_write)(int32_t, const void *, size_t);
    size_t (*stream_write_async)(int32_t, const void *, size_t);
    uint32_t (*future_read)(int32_t, void *);
    uint32_t (*future_read_async)(int32_t, void *);
    uint32_t (*future_write)(int32_t, const void *);
    uint32_t (*future_write_async)(int32_t, const void *);
    uint32_t (*cancel_read)(int32_t);
    uint32_t (*cancel_read_async)(int32_t);
    uint32_t (*cancel_write)(int32_t);
    uint32_t (*cancel_write_async)(int32_t);
    void (*drop_readable)(int32_t);
    void (*drop_writable)(int32_t);
};

// The first type of the function is `stream<u8>`, and the second one `future<result<_, error-code>>`.
#define DECLARE(type, index) \
    IMPORT(#type, index, "new") uint64_t NAME(type##_new)(void); \
    IMPORT(#type, index, "cancel-read") uint32_t NAME(type##_cancel_read)(int32_t); \
    IMPORT_ASYNC(#type, index, "cancel-read") uint32_t NAME(type##_cancel_read_async)(int32_t); \
    IMPORT(#type, index, "cancel-write") uint32_t NAME(type##_cancel_write)(int32_t); \
    IMPORT_ASYNC(#type, index, "cancel-write") uint32_t NAME(type##_cancel_write_async)(int32_t); \
    IMPORT(#type, index, "drop-readable") void NAME(type##_drop_readable)(int32_t); \
    IMPORT(#type, index, "drop-writable") void NAME(type##_drop_writable)(int32_t);
DECLARE(stream, "0")
DECLARE(future, "1")
IMPORT("stream", "0", "read") size_t NAME(stream_read)(int32_t, void *, size_t);
IMPORT_ASYNC("stream", "0", "read") size_t NAME(stream_read_async)(int32_t, void *, size_t);
IMPORT("stream", "0", "write") size_t NAME(stream_write)(int32_t, const void *, size_t);
IMPORT_ASYNC("stream", "0", "write") size_t NAME(stream_write_async)(int32_t, const void *, size_t);
IMPORT("future", "1", "read") uint32_t NAME(future_read)(int32_t, void *);
IMPORT_ASYNC("future", "1", "read") uint32_t NAME(future_read_async)(int32_t, void *);
IMPORT("future", "1", "write") uint32_t NAME(future_write)(int32_t, const void *);
IMPORT_ASYNC("future", "1", "write") uint32_t NAME(future_write_async)(int32_t, const void *);

#define FUNCTIONS(type) \
    .new = NAME(type##_new), \
    .cancel_read = NAME(type##_cancel_read), \
    .cancel_read_async = NAME(type##_cancel_read_async), \
    .cancel_write = NAME(type##_cancel_write), \
    .cancel_write_async = NAME(type##_cancel_write_async), \
    .drop_readable = NAME(type##_drop_readable), \
    .drop_writable = NAME(type##_drop_writable)
#define STREAM_FUNCTIONS { \
    FUNCTIONS(stream), \
    .stream_read = NAME(stream_read), \
    .stream_read_async = NAME(stream_read_async), \
    .stream_write = NAME(stream_write), \
    .stream_write_async = NAME(stream_write_async), \
}
#define FUTURE_FUNCTIONS { \
    FUNCTIONS(future), \
    .future_read = NAME(future_read), \
    .future_read_async = NAME(future_read_async), \
    .future_write = NAME(future_write), \
    .future_write_async = NAME(future_write_async), \
}

#ifdef WIT_BINDGEN
const struct functions wit_bindgen_stream = STREAM_FUNCTIONS, wit_bindgen_future = FUTURE_FUNCTIONS;
#else
extern const struct functions wit_bindgen_stream, wit_bindgen_future;
static const struct functions stream = STREAM_FUNCTIONS, future = FUTURE_FUNCTIONS;

enum { COMPLETED = 0, DROPPED = 1, CANCELLED = 2 };
#define BLOCKED ((uint32_t)-1)

static void expect(int line, uint64_t actual, uint64_t expected) {
    // The low 4 bits are the result, and the others the number of items.
    if ((uint32_t)actual == (uint32_t)expected) return;
    printf("line %d: %x, expected %x\n", line, (unsigned)actual, (unsigned)expected);
    exit(1);
}
#define EXPECT(actual, expected) expect(__LINE__, actual, expected)

static void test_stream(const struct functions *a, const struct functions *b) {
    const uint64_t ends = a->new();
    const int32_t readable = (int32_t)ends, writable = (int32_t)(ends >> 32);
    char buffer[4] = "";

    EXPECT(a->stream_read_async(readable, buffer, 4), BLOCKED);
    EXPECT(b->cancel_read(readable), CANCELLED);
    EXPECT(b->stream_read_async(readable, buffer, 4), BLOCKED);
    EXPECT(a->cancel_read_async(readable), CANCELLED);
    EXPECT(a->stream_write_async(writable, "ab", 2), BLOCKED);
    EXPECT(b->cancel_write_async(writable), CANCELLED);

    EXPECT(b->stream_write_async(writable, "ab", 2), BLOCKED);
    EXPECT(a->stream_read(readable, buffer, 4), 2 << 4 | COMPLETED);
    EXPECT(a->cancel_write(writable) >> 4, 2);
    EXPECT(buffer[0], 'a');
    EXPECT(buffer[1], 'b');

    b->drop_readable(readable);
    EXPECT(b->stream_write(writable, "c", 1), DROPPED);
    a->drop_writable(writable);
}

static void test_future(const struct functions *a, const struct functions *b) {
    const uint64_t ends = a->new();
    const int32_t readable = (int32_t)ends, writable = (int32_t)(ends >> 32);
    _Alignas(8) char result[32] = "";

    EXPECT(a->future_read_async(readable, result), BLOCKED);
    EXPECT(b->cancel_read(readable), CANCELLED);
    EXPECT(b->future_read_async(readable, result), BLOCKED);
    EXPECT(a->cancel_read_async(readable), CANCELLED);
    EXPECT(a->future_write_async(writable, result), BLOCKED);
    EXPECT(b->cancel_write(writable), CANCELLED);
    EXPECT(b->future_write_async(writable, result), BLOCKED);
    EXPECT(a->cancel_write_async(writable), CANCELLED);

    b->drop_readable(readable);
    EXPECT(b->future_write(writable, result), DROPPED);
    a->drop_writable(writable);
}

int main(void) {
    test_stream(&stream, &wit_bindgen_stream);
    test_stream(&wit_bindgen_stream, &stream);
    test_future(&future, &wit_bindgen_future);
    test_future(&wit_bindgen_future, &future);

    // libc reads a file with the same functions.
    char text[8] = "";
    FILE *const file = fopen("/files/file-with-a-long-name-0.txt", "r");
    if (!file || fread(text, 1, sizeof text, file) != 5 || fclose(file)) return 1;
    puts("ok");
    return 0;
}
#endif
