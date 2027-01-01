// The host calls an export, its callback, a destructor and `cabi_realloc` while other threads wait. They must not use
// the stack or the thread-local variables of these threads.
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
IMPORT("[export]wasi:cli/run@0.3.0", "[task-return]run") void return_result(int is_err);
IMPORT("[export]things", "[resource-new]thing") int new_thing(int thing);
IMPORT("[export]things", "[resource-drop]thing") void drop_thing(int handle);

enum { main_value = 1, short_value, first_value, thread_count = 3 };

static _Thread_local char value;
static pthread_t main_thread, threads[thread_count];
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static int set, callback_count, drop_count;

// Uses a part of the stack, and lets other threads run.
__attribute__((noinline)) static void use_stack(char id, int yield_count) {
    char data[10000];
    memset(data, id, sizeof data);
    __asm__ volatile("" : : "r"(data) : "memory");
    for (int i = 0; i < yield_count; i++) {
        usleep(1000);
        CHECK(value == id);
    }
    for (size_t i = 0; i < sizeof data; i++) CHECK(data[i] == id);
}

static void *run_thread(void *arg) {
    CHECK(value == 0);
    value = (char)(intptr_t)arg;
    use_stack(value, value == short_value ? 1 : 100);
    return NULL;
}

static int wait_again(void) {
    int wait = start_wait(5000000);
    CHECK((wait & 15) == 1);
    join_set(wait >> 4, set);
    return 2 | set << 4;
}

EXPORT("[async-lift]wasi:cli/run@0.3.0#run") int run(void) {
    CHECK(value == 0);
    value = main_value;
    main_thread = pthread_self();
    for (int i = 0; i < thread_count; i++) {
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

    CHECK(pthread_mutex_lock(&mutex) == 0);
    drop_thing(new_thing(7));
    CHECK(pthread_mutex_unlock(&mutex) == 0);
    CHECK(value == main_value && drop_count == ++callback_count);

    slice list;
    get_arguments(&list);
    slice *arguments = (slice *)(uintptr_t)list.ptr;
    CHECK(list.len == 2 && arguments[1].len == 4 && memcmp((char *)(uintptr_t)arguments[1].ptr, "word", 4) == 0);
    for (size_t i = 0; i < list.len; i++) free((void *)(uintptr_t)arguments[i].ptr);
    free(arguments);

    if (callback_count < 5) return wait_again();
    for (int i = 0; i < thread_count; i++) CHECK(pthread_join(threads[i], NULL) == 0);
    CHECK(value == main_value);
    puts("ok");
    fflush(stdout);
    return_result(0);
    return 0;
}

// The call that drops the resource has not ended, so this is not the same thread.
EXPORT("things#[dtor]thing") void destroy_thing(int thing) {
    CHECK(thing == 7);
    CHECK(value == (drop_count == 0 ? 0 : first_value + thread_count));
    value = first_value + thread_count;
    CHECK(!pthread_equal(pthread_self(), main_thread) && pthread_mutex_trylock(&mutex) == EBUSY);
    use_stack(value, 0);
    drop_count++;
}
