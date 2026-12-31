// The strings of one world are UTF-16, those of another one and of libc are UTF-8.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <uchar.h>

typedef struct { char16_t *ptr; size_t len; } string16;

__attribute__((import_module("wasi:cli/environment@0.2.0"), import_name("get-environment")))
void get_environment(struct { struct { string16 name, value; } *ptr; size_t len; } *result);

/// Returns the value of the environment variable `GREETING`, a space, and the name.
__attribute__((export_name("test:utf16/texts#greet"))) string16 *greet(const char16_t *name, size_t len) {
    static string16 result;
    struct { struct { string16 name, value; } *ptr; size_t len; } variables;
    get_environment((void *)&variables);
    for (size_t i = 0; i < variables.len; i++) {
        const string16 variable = variables.ptr[i].name, value = variables.ptr[i].value;
        if (variable.len != 8 || memcmp(variable.ptr, u"GREETING", 16) != 0) continue;
        result.len = value.len + 1 + len;
        result.ptr = malloc(result.len * sizeof *result.ptr);
        memcpy(result.ptr, value.ptr, value.len * 2);
        result.ptr[value.len] = u' ';
        memcpy(result.ptr + value.len + 1, name, len * 2);
        printf("%zu units, %zu bytes\n", value.len, strlen(getenv("GREETING")));
        fflush(stdout);
        return &result;
    }
    abort();
}

__attribute__((export_name("test:utf16/sizes#size"))) size_t size(const char *text, size_t len) {
    (void)text;
    return len;
}
