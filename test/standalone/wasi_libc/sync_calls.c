// The async functions of WASI have two types: for synchronous calls, as in bindings from
// `wit-bindgen c --sync all`, and for asynchronous ones, with `[async-lower]` or the plain name.
// libc also uses these functions.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            printf("%s:%d: %s\n", __FILE__, __LINE__, #ok); \
            exit(1); \
        } \
    } while (0)

#define IMPORT(module, name) __attribute__((import_module(module), import_name(name)))
#define CLOCK "wasi:clocks/monotonic-clock@0.3.0"
#define FILES "wasi:filesystem/types@0.3.0"

IMPORT(CLOCK, "now") uint64_t now(void);
IMPORT(CLOCK, "wait-for") void wait_for(uint64_t nanoseconds);
IMPORT(CLOCK, "wait-for") uint32_t start_wait_for(uint64_t nanoseconds);
IMPORT(CLOCK, "[async-lower]wait-for") uint32_t lower_wait_for(uint64_t nanoseconds);

IMPORT("$root", "[waitable-set-new]") uint32_t set_new(void);
IMPORT("$root", "[waitable-join]") void join(uint32_t waitable, uint32_t set);
IMPORT("$root", "[waitable-set-wait]") uint32_t set_wait(uint32_t set, uint32_t *event);
IMPORT("$root", "[subtask-drop]") void subtask_drop(uint32_t subtask);

// Wasmtime 52 writes pointers with 32 bits, also on wasm64.
typedef struct { uint32_t ptr, len; } directory_list;
typedef struct { uint32_t descriptor, path, path_len; } directory;
typedef struct { uint32_t is_error; union { uint32_t descriptor; uint32_t error[4]; }; } open_result;

IMPORT("wasi:filesystem/preopens@0.3.0", "get-directories")
void get_directories(directory_list *result);
// More than four parameters, so the asynchronous call has a pointer to them.
IMPORT(FILES, "[method]descriptor.open-at")
void open_at(uint32_t self, uint32_t path_flags, const char *path, size_t len, uint32_t open_flags, uint32_t flags, open_result *result);
IMPORT(FILES, "[method]descriptor.is-same-object") int is_same_object(uint32_t self, uint32_t other);
IMPORT(FILES, "[method]descriptor.is-same-object") uint32_t start_is_same_object(uint32_t self, uint32_t other, uint8_t *result);
IMPORT(FILES, "[resource-drop]descriptor") void descriptor_drop(uint32_t self);

enum { SUBTASK_RETURNED = 2, READ = 1 };

static const uint64_t ms = 1000000;

static void finish(uint32_t status) {
    if ((status & 0xf) == SUBTASK_RETURNED) return;
    const uint32_t subtask = status >> 4, set = set_new();
    uint32_t event[2] = {0, 0};
    join(subtask, set);
    while (event[1] != SUBTASK_RETURNED) set_wait(set, event);
    CHECK(event[0] == subtask);
    subtask_drop(subtask);
}

int main(void) {
    uint64_t start = now();
    wait_for(50 * ms);
    CHECK(now() - start >= 50 * ms);

    start = now();
    const uint32_t first = start_wait_for(200 * ms), second = lower_wait_for(200 * ms);
    CHECK(now() - start < 190 * ms);
    finish(first);
    finish(second);
    CHECK(now() - start >= 200 * ms);
    CHECK(nanosleep(&(struct timespec){.tv_nsec = 10 * ms}, NULL) == 0);

    directory_list directories;
    get_directories(&directories);
    CHECK(directories.len == 1);
    const uint32_t root = ((const directory *)(uintptr_t)directories.ptr)->descriptor;
    const char name[] = "file-with-a-long-name-0.txt";
    open_result result;
    open_at(root, 0, name, strlen(name), 0, READ, &result);
    CHECK((result.is_error & 0xff) == 0);
    CHECK(is_same_object(root, root) == 1 && is_same_object(root, result.descriptor) == 0);
    uint8_t is_same = 2;
    finish(start_is_same_object(root, root, &is_same));
    CHECK(is_same == 1);
    descriptor_drop(result.descriptor);

    char content[6] = "";
    FILE *file = fopen("/files/file-with-a-long-name-0.txt", "r");
    CHECK(file != NULL && fread(content, 1, 5, file) == 5 && strcmp(content, "hello") == 0);

    puts("ok");
    return 0;
}