#define _GNU_SOURCE
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static _Thread_local int counter = 1;

static void *increment(void *result) {
    *(int *)result = ++counter;
    return result;
}

int main(void) {
    pthread_attr_t attributes;
    size_t stack_size = 0, guard_size = 0;
    if (pthread_attr_init(&attributes)) return 1;
    if (pthread_attr_getstacksize(&attributes, &stack_size) || stack_size < 128 * 1024 || stack_size > 8 << 20) return 2;
    if (pthread_attr_getguardsize(&attributes, &guard_size) || guard_size != 8192) return 3;

    pthread_t thread;
    int result = 0;
    void *returned = NULL;
    if (pthread_create(&thread, &attributes, increment, &result)) return 4;
    if (pthread_join(thread, &returned) || returned != &result) return 5;
    if (result != 2 || counter != 1) return 6;

    // The limit is 1 MiB.
    if (pthread_attr_setguardsize(&attributes, SIZE_MAX / 16 + 1) || pthread_setattr_default_np(&attributes)) return 7;
    if (pthread_getattr_default_np(&attributes) || pthread_attr_getguardsize(&attributes, &guard_size)) return 8;
    if (guard_size != 1 << 20) return 9;

    char text[32];
    snprintf(text, sizeof(text), "%d %s %d", 1, "two", 3);
    return strcmp(text, "1 two 3") ? 10 : 0;
}
