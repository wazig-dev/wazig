// Always compiled for Preview 2, also when it is linked for Preview 3. .NET does the same.
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wasi/wasip2.h>

_Static_assert(offsetof(wasip2_string_t, len) == sizeof(uint8_t *), "string layout");
_Static_assert(sizeof(wasip2_string_t) == sizeof(uint8_t *) + sizeof(size_t), "string size");
_Static_assert(offsetof(wasip2_list_string_t, len) == sizeof(wasip2_string_t *), "list layout");
_Static_assert(sizeof(wasip2_list_string_t) == sizeof(wasip2_string_t *) + sizeof(size_t), "list size");

int main(int argc, char **argv) {
    wasip2_list_string_t args;
    environment_get_arguments(&args);
    if (args.len != (size_t)argc) {
        printf("%zu arguments instead of %d\n", args.len, argc);
        return 1;
    }
    for (size_t i = 0; i < args.len; i++) {
        wasip2_string_t arg = args.ptr[i];
        if (arg.len != strlen(argv[i]) || memcmp(arg.ptr, argv[i], arg.len) != 0) return 1;
        if (i != 0) printf("%.*s\n", (int)arg.len, (const char *)arg.ptr);
        // An empty string has no allocation behind its pointer.
        if (arg.len != 0) free(arg.ptr);
    }
    free(args.ptr);
    return 0;
}