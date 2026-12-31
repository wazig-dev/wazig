// While a program exits, functions and C++ destructors can still register other ones. `exit` then calls those
// before the older ones. `main` returns 1, so the program only succeeds if `finish` runs.

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void use_static_object(void); // in exit.cpp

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
    puts("ok");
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
