// The program itself calls imports that let other threads run, and not through libc. After each call, it must still
// have its own stack pointer and thread-local variables.
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define IMPORT(module, name) __attribute__((import_module(module), import_name(name)))

// `exit` would wait for a stream that is still locked.
#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #ok); \
            _Exit(1); \
        } \
    } while (0)

// libc imports the same function for asynchronous calls.
IMPORT("wasi:clocks/monotonic-clock@0.3.0", "wait-for") void wait_for(uint64_t nanoseconds);
IMPORT("wasi:clocks/monotonic-clock@0.3.0", "[async-lower]wait-for") int start_wait(uint64_t nanoseconds);

IMPORT("$root", "[waitable-set-new]") int new_set(void);
IMPORT("$root", "[waitable-set-wait]") int wait_set(int set, int *event);
IMPORT("$root", "[waitable-set-drop]") void drop_set(int set);
IMPORT("$root", "[waitable-join]") void join_set(int waitable, int set);
IMPORT("$root", "[subtask-cancel]") int cancel_subtask(int subtask);
IMPORT("$root", "[subtask-drop]") void drop_subtask(int subtask);

IMPORT("$root", "[future-new-unit]") int64_t new_future(void);
IMPORT("$root", "[future-read-unit]") int read_future(int reader, void *buffer);
IMPORT("$root", "[async-lower][future-read-unit]") int start_read_future(int reader, void *buffer);
IMPORT("$root", "[future-write-unit]") int write_future(int writer, const void *buffer);
IMPORT("$root", "[future-cancel-read-unit]") int cancel_read_future(int reader);
IMPORT("$root", "[future-drop-readable-unit]") void drop_future_reader(int reader);
IMPORT("$root", "[future-drop-writable-unit]") void drop_future_writer(int writer);
IMPORT("$root", "[stream-new-unit]") int64_t new_stream(void);
IMPORT("$root", "[stream-read-unit]") size_t read_stream(int reader, void *buffer, size_t count);
IMPORT("$root", "[stream-write-unit]") size_t write_stream(int writer, const void *buffer, size_t count);
IMPORT("$root", "[stream-drop-readable-unit]") void drop_stream_reader(int reader);
IMPORT("$root", "[stream-drop-writable-unit]") void drop_stream_writer(int writer);

IMPORT("$root", "[thread-index]") int thread_index(void);
IMPORT("$root", "[thread-yield]") int yield_thread(void);
IMPORT("$root", "[thread-suspend]") int suspend_thread(void);
IMPORT("$root", "[thread-resume-later]") void resume_later(int thread);
IMPORT("$root", "[thread-suspend-then-resume]") int suspend_then_resume(int thread);
IMPORT("$root", "[thread-yield-then-resume]") int yield_then_resume(int thread);
IMPORT("$root", "[thread-suspend-then-promote]") int suspend_then_promote(int thread);
IMPORT("$root", "[thread-yield-then-promote]") int yield_then_promote(int thread);

enum { main_id = 1, other_id, partner_id, first_id };

static _Thread_local int value;
static volatile int turns, done;
static int turn_count;

__attribute__((noinline)) static uintptr_t stack_pointer(void) {
    uintptr_t result;
#ifdef __wasm64__
    __asm__ volatile(".globaltype __stack_pointer, i64\nglobal.get __stack_pointer\nlocal.set %0" : "=r"(result));
#else
    __asm__ volatile(".globaltype __stack_pointer, i32\nglobal.get __stack_pointer\nlocal.set %0" : "=r"(result));
#endif
    return result;
}

// The compiler can't keep the address of the variable from before the call.
__attribute__((noinline)) static int get_value(void) {
    __asm__ volatile("" : : : "memory");
    return value;
}

// If `is_turn`, another thread should run during the call, so that it can change something. But on a busy computer, the
// call may not have to wait, so this counts how often it was so.
#define CHECK_WAIT(is_turn, call) \
    do { \
        int id = get_value(), old_turns = turns; \
        uintptr_t old = stack_pointer(); \
        call; \
        uintptr_t new = stack_pointer(); \
        CHECK(new == old); \
        CHECK(get_value() == id); \
        if ((is_turn) && turns != old_turns) turn_count++; \
    } while (0)

// This thread is always ready, so it runs whenever another one waits.
static void *run_other(void *arg) {
    value = other_id;
    while (!done) {
        turns++;
        CHECK_WAIT(0, yield_thread());
    }
    return NULL;
}

static void use_waitables(int is_turn) {
    CHECK_WAIT(is_turn, wait_for(2000000));

    int set = new_set(), event[2];
    // On a busy computer, a short wait can end before the call returns. Then there is no subtask to wait for.
    int wait;
    for (uint64_t ns = 2000000; ((wait = start_wait(ns)) & 15) != 1;) ns *= 2;
    join_set(wait >> 4, set);
    CHECK_WAIT(is_turn, CHECK(wait_set(set, event) == 1 && event[0] == wait >> 4));
    join_set(wait >> 4, 0);
    drop_subtask(wait >> 4);
    drop_set(set);

    wait = start_wait(1000000000000);
    CHECK((wait & 15) == 1);
    CHECK_WAIT(0, CHECK(cancel_subtask(wait >> 4) == 4));
    drop_subtask(wait >> 4);

    CHECK_WAIT(is_turn, for (int i = 0; i < 3; i++) yield_thread());
}

typedef struct { int first, second; } ends;

static void *use_other_ends(void *arg) {
    value = partner_id;
    ends *writers = arg;
    wait_for(2000000);
    CHECK_WAIT(0, CHECK(write_future(writers->first, NULL) == 0));
    wait_for(2000000);
    CHECK_WAIT(0, CHECK(write_stream(writers->second, NULL, 5) >> 4 == 5));
    return NULL;
}

static void use_futures(int is_turn) {
    int64_t future = new_future(), stream = new_stream();
    ends writers = {(int)(future >> 32), (int)(stream >> 32)};
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, use_other_ends, &writers) == 0);
    CHECK_WAIT(is_turn, CHECK(read_future((int)future, NULL) == 0));
    CHECK_WAIT(is_turn, CHECK(read_stream((int)stream, NULL, 5) >> 4 == 5));
    CHECK(pthread_join(thread, NULL) == 0);
    drop_future_reader((int)future);
    drop_future_writer(writers.first);
    drop_stream_reader((int)stream);
    drop_stream_writer(writers.second);

    future = new_future();
    CHECK(start_read_future((int)future, NULL) == -1);
    CHECK_WAIT(0, cancel_read_future((int)future));
    drop_future_reader((int)future);
}

typedef struct { int thread, partner, step; } pair;

static void *suspend_partner(void *arg) {
    value = partner_id;
    pair *p = arg;
    p->partner = thread_index();
    p->step++;
    CHECK_WAIT(0, suspend_thread()); // until `yield_then_resume`
    p->step++;
    CHECK_WAIT(0, suspend_thread()); // until `suspend_then_resume`
    p->step++;
    resume_later(p->thread);
    CHECK_WAIT(0, yield_thread()); // `yield_then_promote` and `suspend_then_promote` can end this
    while (p->step == 3) CHECK_WAIT(0, yield_thread());
    resume_later(p->thread);
    return NULL;
}

static void use_threads(void) {
    pair p = {thread_index(), 0, 0};
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, suspend_partner, &p) == 0);
    while (p.step == 0) CHECK_WAIT(0, yield_thread());
    CHECK_WAIT(0, yield_then_resume(p.partner));
    CHECK(p.step == 2);
    CHECK_WAIT(0, suspend_then_resume(p.partner));
    CHECK(p.step == 3);
    CHECK_WAIT(0, yield_then_promote(p.partner));
    p.step++;
    CHECK_WAIT(0, suspend_then_promote(p.partner));
    CHECK(pthread_join(thread, NULL) == 0);
}

// Waits with a part of the stack in use, and with other calls that wait above it.
__attribute__((noinline)) static void use_stack(int depth, int is_turn) {
    int data[500], id = get_value();
    for (int i = 0; i < 500; i++) data[i] = id * 1000 + i + depth;
    __asm__ volatile("" : : "r"(data) : "memory");
    if (depth % 3 == 0) use_waitables(is_turn);
    if (depth % 3 == 1) use_futures(is_turn);
    if (depth % 3 == 2) use_threads();
    if (depth != 0) use_stack(depth - 1, is_turn);
    CHECK_WAIT(is_turn, wait_for(300000 * (uint64_t)id));
    for (int i = 0; i < 500; i++) CHECK(data[i] == id * 1000 + i + depth);
}

static void *run_thread(void *arg) {
    value = (int)(intptr_t)arg;
    use_stack(5, 0);
    return NULL;
}

int main(void) {
    value = main_id;
    pthread_t other, threads[4];
    CHECK(pthread_create(&other, NULL, run_other, NULL) == 0);
    use_stack(5, 1);
    CHECK(turn_count >= 4);
    for (int i = 0; i < 4; i++) CHECK(pthread_create(&threads[i], NULL, run_thread, (void *)(intptr_t)(first_id + i)) == 0);
    use_stack(5, 0);
    for (int i = 0; i < 4; i++) CHECK(pthread_join(threads[i], NULL) == 0);
    done = 1;
    CHECK(pthread_join(other, NULL) == 0 && value == main_id);
    puts("ok");
    return 0;
}
