// Worlds of the program have different parts of this interface.
#include <stdint.h>
#include <stdio.h>

#define IMPORT(name) __attribute__((import_module("wasi:clocks/monotonic-clock@0.3.0"), import_name(name)))

// In the metadata of an object.
IMPORT("now") uint64_t now(void);
// In a WIT file.
IMPORT("get-resolution") uint64_t get_resolution(void);
// Only in the bundled interface.
IMPORT("wait-for") void wait_for(uint64_t nanoseconds);

__attribute__((export_name("twice"))) uint32_t twice(uint32_t n) { return 2 * n; }

int main(void) {
    uint64_t start = now();
    uint64_t duration = get_resolution() + 1000000;
    wait_for(duration);
    if (now() - start < duration) return 1;
    puts("ok");
    return 0;
}
