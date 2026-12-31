#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define IMPORT(name) __attribute__((import_module("$root"), import_name(name)))

IMPORT("[error-context-new-utf8]") uint32_t new_utf8(const void *text, size_t len);
IMPORT("[error-context-new-utf16]") uint32_t new_utf16(const void *text, size_t len);
IMPORT("[error-context-new-latin1+utf16]") uint32_t new_latin1_utf16(const void *text, size_t len);
IMPORT("[error-context-debug-message-utf8]") void message_utf8(uint32_t error, void *result);
IMPORT("[error-context-debug-message-utf16]") void message_utf16(uint32_t error, void *result);
IMPORT("[error-context-debug-message-latin1+utf16]") void message_latin1_utf16(uint32_t error, void *result);
IMPORT("[error-context-drop]") void drop_error(uint32_t error);

// The highest bit of the length says that a string with the encoding `latin1+utf16` is UTF-16.
#define UTF16_TAG (SIZE_MAX / 2 + 1)

struct encoding {
    uint32_t (*new)(const void *, size_t);
    void (*message)(uint32_t, void *);
    const void *text;
    size_t len, size;
};

static int check(const struct encoding *from, const struct encoding *to) {
    const uint32_t error = from->new(from->text, from->len);
    struct { void *ptr; size_t len; } message;
    to->message(error, &message);
    drop_error(error);
    const int is_same = message.len == to->len && memcmp(message.ptr, to->text, to->size) == 0;
    free(message.ptr);
    return is_same;
}

int main(void) {
    // Has to be aligned like UTF-16.
    static const _Alignas(2) char latin1[] = "caf\xe9";
    // The first text is Latin-1, and the second one is not.
    const struct encoding texts[2][3] = {
        {
            {new_utf8, message_utf8, "caf\xc3\xa9", 5, 5},
            {new_utf16, message_utf16, u"caf\u00e9", 4, 8},
            {new_latin1_utf16, message_latin1_utf16, latin1, 4, 4},
        },
        {
            {new_utf8, message_utf8, "\xe2\x82\xac 5", 5, 5},
            {new_utf16, message_utf16, u"\u20ac 5", 3, 6},
            {new_latin1_utf16, message_latin1_utf16, u"\u20ac 5", 3 | UTF16_TAG, 6},
        },
    };
    for (int text = 0; text < 2; text++) {
        for (int from = 0; from < 3; from++) {
            for (int to = 0; to < 3; to++) {
                if (check(&texts[text][from], &texts[text][to])) continue;
                printf("wrong message: text %d, from %d to %d\n", text, from, to);
                return 1;
            }
        }
    }
    puts("ok");
    return 0;
}
