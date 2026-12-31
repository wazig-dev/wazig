// While a program exits, functions and C++ destructors can still register other ones. `exit` then calls those
// before the older ones. `main` returns 1, so the program only succeeds if `finish` runs. After the last function,
// it is too late: `atexit` fails, also if no function was registered before.

#define _GNU_SOURCE
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

void use_static_object(void); // in exit.cpp

static void too_late(void) {
    _Exit(7);
}

#ifndef __wasi__ // There, `exit` calls it together with the other functions.
__attribute__((destructor)) static void destructor(void) {
    if (!atexit(too_late)) _Exit(8);
}
#endif

// `exit` flushes the streams at the end.
static ssize_t write_at_exit(void *cookie, const char *text, size_t len) {
    if (!atexit(too_late)) _Exit(9);
    return write(STDOUT_FILENO, text, len);
}

static void print_at_exit(const char *text) {
    FILE *stream = fopencookie(NULL, "w", (cookie_io_functions_t){ .write = write_at_exit });
    if (!stream || fputs(text, stream) < 0) _Exit(10);
}

#ifdef FIRST_CALL_IS_TOO_LATE
int main(void) {
    print_at_exit("ok\n");
    return 0;
}
#else

static char calls[128];

void add_call(char name) {
    size_t len = strlen(calls);
    // For example, if `exit` calls the same functions again and again.
    if (len == sizeof(calls) - 1) _Exit(6);
    calls[len] = name;
}

static void add(void (*function)(void)) {
    if (atexit(function)) _Exit(2);
}

static void second(void) {
    add_call('d');
}

static void first(void) {
    add_call('c');
    add(second);
}

static void from_thread(void) {
    add_call('f');
}

static void *add_from_thread(void *arg) {
    add(from_thread);
    return arg;
}

static void wait_for_thread(void) {
    add_call('e');
#ifdef __wasi__
    add_from_thread(NULL);
#else
    pthread_t thread;
    if (pthread_create(&thread, NULL, add_from_thread, NULL) || pthread_join(thread, NULL)) _Exit(3);
#endif
}

static void one_of_many(void) {
    add_call('.');
}

// The libc has space for 32 functions before it needs more memory.
static void add_many(void) {
    add_call('m');
    for (int i = 0; i < 40; i++) add(one_of_many);
}

static void exit_again(void) {
    add_call('x');
    exit(4);
}

static void finish(void) {
#define MANY "........................................"
    if (strcmp(calls, "mabcdefm" MANY "x" MANY)) {
        fprintf(stderr, "%s\n", calls);
        _Exit(5);
    }
    print_at_exit("ok\n");
    exit(0);
}

static void last(void) {
    add(finish);
}

int main(void) {
    add(last);
    add_many();
    add(exit_again);
    add(add_many);
    add(wait_for_thread);
    add(first);
    use_static_object();
    return 1;
}
#endif
