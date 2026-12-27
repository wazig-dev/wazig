#ifndef __WASI_WASIP2_H
#define __WASI_WASIP2_H

// The part of wasi-libc's generated bindings for Preview 2 that this libc implements.

#ifdef __wasip2__

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct wasip2_string_t {
    uint8_t *ptr;
    size_t len;
} wasip2_string_t;

typedef struct {
    wasip2_string_t *ptr;
    size_t len;
} wasip2_list_string_t;

/// Get the arguments of the program. The strings do not end with a null byte. The caller releases each
/// string and the list with `free`, except empty ones, which have no allocation behind their pointer.
void environment_get_arguments(wasip2_list_string_t *ret);

#ifdef __cplusplus
}
#endif

#endif

#endif
