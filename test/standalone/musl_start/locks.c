// Several threads can call these functions at the same time, because they have a lock.

#define _GNU_SOURCE
#include <dirent.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { threads = 4, numbers = 50000, files = 1000 };

static int run_threads(void *(*function)(void *), void *arg) {
    pthread_t list[threads];
    int ok = 1;
    for (int i = 0; i < threads; i++) if (pthread_create(&list[i], NULL, function, arg)) return 0;
    for (int i = 0; i < threads; i++) {
        void *result;
        ok &= !pthread_join(list[i], &result) && !result;
    }
    return ok;
}

static atomic_ullong sum;

static void *add_numbers(void *arg) {
    unsigned long long part = 0;
    for (int i = 0; i < numbers; i++) part += random();
    sum += part;
    return NULL;
}

// Together, the threads get the same numbers as one thread.
static int random_numbers(void) {
    unsigned long long expected = 0;
    srandom(1);
    for (int i = 0; i < threads * numbers; i++) expected += random();
    srandom(1);
    return run_threads(add_numbers, NULL) && sum == expected;
}

static atomic_int seen[files];

static void *read_directory(void *directory) {
    struct dirent entry, *result;
    while (!readdir_r(directory, &entry, &result)) {
        if (!result) return NULL;
        if (entry.d_name[0] == '.') continue;
        int number = atoi(entry.d_name);
        if (number < 0 || number >= files) return directory;
        seen[number]++;
    }
    return directory;
}

// Each entry of the directory is for one of the threads.
static int directory_entries(void) {
    char path[] = "/tmp/wazig-locks-XXXXXX", name[16];
    int fd, ok = 1;
    if (!mkdtemp(path) || (fd = open(path, O_RDONLY | O_DIRECTORY)) < 0) return 0;
    for (int i = 0; i < files; i++) {
        snprintf(name, sizeof(name), "%d", i);
        ok &= !close(openat(fd, name, O_CREAT | O_WRONLY, 0600));
    }
    DIR *directory = opendir(path);
    ok = ok && directory && run_threads(read_directory, directory);
    for (int i = 0; i < files; i++) {
        snprintf(name, sizeof(name), "%d", i);
        ok &= !unlinkat(fd, name, 0) && seen[i] == 1;
    }
    return !rmdir(path) && ok;
}

int main(void) {
    if (!random_numbers()) return 1;
    if (!directory_entries()) return 2;
    return 0;
}
