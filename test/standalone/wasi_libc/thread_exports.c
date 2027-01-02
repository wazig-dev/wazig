// The host calls an export, its callback, a destructor and `cabi_realloc` while other threads wait. They must not use
// the stack or the thread-local variables of these threads. With `ZIG_THREADS`, the threads are from `std.Thread` in an
// object without libc. With the argument `overflow`, a call needs more than its stack.
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define IMPORT(module, name) __attribute__((import_module(module), import_name(name)))
#define EXPORT(name) __attribute__((export_name(name)))

// `exit` would wait for a stream that is still locked.
#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #ok); \
            _Exit(1); \
        } \
    } while (0)

// Wasmtime 52 writes pointers with 32 bits, also on wasm64.
typedef struct { uint32_t ptr, len; } slice;

IMPORT("$root", "[waitable-set-new]") int new_set(void);
IMPORT("$root", "[waitable-join]") void join_set(int waitable, int set);
IMPORT("$root", "[subtask-drop]") void drop_subtask(int subtask);
IMPORT("wasi:clocks/monotonic-clock@0.3.0", "[async-lower]wait-for") int start_wait(uint64_t nanoseconds);
IMPORT("wasi:cli/environment@0.3.0", "get-arguments") void get_arguments(slice *result);
IMPORT("[export]things", "[resource-new]thing") int new_thing(int thing);
IMPORT("[export]things", "[resource-drop]thing") void drop_thing(int handle);

enum { main_value = 1, short_value, first_value, thread_count = 3 };

// In `thread_exports_object.zig`.
void start_zig_threads(int first_value);
void join_zig_threads(void);

static _Thread_local char value;
static char realloc_value, overflow;
static pthread_t main_thread, threads[thread_count];
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER, turn = PTHREAD_MUTEX_INITIALIZER;
static int set, callback_count, drop_count;

// Uses a part of the stack, and lets other threads run.
__attribute__((noinline)) static void use_stack(char id, int yield_count) {
    char data[10000];
    memset(data, id, sizeof data);
    __asm__ volatile("" : : "r"(data) : "memory");
    for (int i = 0; i < yield_count; i++) {
        // For libc, threads that it did not start are the main thread.
        if (!ZIG_THREADS) CHECK(pthread_mutex_lock(&turn) == 0);
        usleep(1000);
        if (!ZIG_THREADS) CHECK(pthread_mutex_unlock(&turn) == 0);
        CHECK(value == id);
    }
    for (size_t i = 0; i < sizeof data; i++) CHECK(data[i] == id);
}

// Instead of the one of libc. It needs more stack than wasi-libc would give it.
EXPORT("cabi_realloc") void *allocate_result(void *ptr, size_t old_size, size_t alignment, size_t new_size) {
    char data[40000];
    memset(data, 1, sizeof data);
    __asm__ volatile("" : : "r"(data) : "memory");
    realloc_value = value;
    return realloc(ptr, new_size);
}

static void check_arguments(char id) {
    slice list;
    get_arguments(&list);
    CHECK(realloc_value == id && value == id);
    slice *arguments = (slice *)(uintptr_t)list.ptr;
    CHECK(list.len == 2);
    if (arguments[1].len == 8) overflow = 1;
    else CHECK(arguments[1].len == 4 && memcmp((char *)(uintptr_t)arguments[1].ptr, "word", 4) == 0);
    for (size_t i = 0; i < list.len; i++) free((void *)(uintptr_t)arguments[i].ptr);
    free(arguments);
}

void *run_thread(void *arg) {
    CHECK(value == 0);
    char id = (char)(intptr_t)arg;
    value = id;
    check_arguments(id);
    use_stack(id, id == short_value ? 1 : 50);
    check_arguments(id);
    return NULL;
}

// The destructor interrupts this call, so it is not the same thread.
static void drop(void) {
    CHECK(pthread_mutex_lock(&mutex) == 0);
    int old_count = drop_count;
    drop_thing(new_thing(7));
    CHECK(pthread_mutex_unlock(&mutex) == 0);
    CHECK(value == main_value && drop_count == old_count + 1);
}

static int wait_again(void) {
    // On a busy computer, a short wait can end before the call returns. Then there is no callback.
    int wait;
    for (uint64_t ns = 5000000; ((wait = start_wait(ns)) & 15) != 1;) ns *= 2;
    join_set(wait >> 4, set);
    return 2 | set << 4;
}

EXPORT("[async-lift]wasi:cli/run@0.3.0#run") int run(void) {
    CHECK(value == 0);
    value = main_value;
    main_thread = pthread_self();
    check_arguments(main_value);
    // Before the program has other threads, and again in each callback.
    drop();
    if (ZIG_THREADS) start_zig_threads(first_value);
    else for (int i = 0; i < thread_count; i++) {
        CHECK(pthread_create(&threads[i], NULL, run_thread, (void *)(intptr_t)(first_value + i)) == 0);
    }
    use_stack(main_value, 3);
    set = new_set();
    return wait_again();
}

EXPORT("[callback][async-lift]wasi:cli/run@0.3.0#run") int continue_run(int event, int subtask, int state) {
    CHECK(event == 1 && state == 2);
    join_set(subtask, 0);
    drop_subtask(subtask);

    CHECK(value == main_value && pthread_equal(pthread_self(), main_thread));
    use_stack(main_value, 2);

    // The memory of this thread is free before the next call.
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, run_thread, (void *)short_value) == 0);
    CHECK(pthread_join(thread, NULL) == 0);

    drop();
    check_arguments(main_value);
    if (++callback_count < 5) return wait_again();
    if (ZIG_THREADS) join_zig_threads();
    else for (int i = 0; i < thread_count; i++) CHECK(pthread_join(threads[i], NULL) == 0);
    CHECK(value == main_value);
    puts("ok");
    // This is the last thread, so the program ends. The threads for the calls of the destructor don't count.
    pthread_exit(NULL);
}

// As large as the stack.
__attribute__((noinline)) static void use_whole_stack(void) {
    char data[1024 * 1024];
    memset(data, 1, sizeof data);
    __asm__ volatile("" : : "r"(data) : "memory");
}

EXPORT("things#[dtor]thing") void destroy_thing(int thing) {
    CHECK(thing == 7);
    CHECK(value == (drop_count == 0 ? 0 : first_value + thread_count));
    value = first_value + thread_count;
    CHECK(!pthread_equal(pthread_self(), main_thread) && pthread_mutex_trylock(&mutex) == EBUSY);
    use_stack(value, 0);
    drop_count++;
    if (overflow) use_whole_stack();
}
