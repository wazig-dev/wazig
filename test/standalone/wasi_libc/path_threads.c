// While a thread waits for a file, another thread uses other paths. `/files` and `/folder1` are the same empty folder.
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            fprintf(stderr, "%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            _Exit(1); \
        } \
    } while (0)

static volatile int is_done;

static void *use_other_folder(void *arg) {
    struct stat first, info;
    CHECK(stat("/folder1/a-longer-name/empty", &first) == 0);
    while (!is_done) CHECK(stat("/folder1/a-longer-name/empty", &info) == 0 && info.st_ino == first.st_ino);
    return NULL;
}

static void *change_folder(void *path) {
    CHECK(chdir(path) == 0);
    return NULL;
}

int main(void) {
    pthread_t thread;
    struct stat first, info;
    CHECK(mkdir("/files/a-longer-name", 0777) == 0 && mkdir("/files/a-longer-name/empty", 0777) == 0);
    CHECK(mkdir("/files/folder", 0777) == 0 && stat("/files/folder", &first) == 0);

    CHECK(pthread_create(&thread, NULL, use_other_folder, NULL) == 0);
    for (int i = 0; i < 50; i++) {
        CHECK(stat("/files/folder", &info) == 0 && info.st_ino == first.st_ino);
        // `remove` tries `unlink` first, and then `rmdir`.
        CHECK(mkdir("/files/removed", 0777) == 0 && remove("/files/removed") == 0);
    }
    is_done = 1;
    CHECK(pthread_join(thread, NULL) == 0);

    for (int i = 0; i < 50; i++) {
        char cwd[64];
        CHECK(pthread_create(&thread, NULL, change_folder, "/folder1/a-longer-name") == 0);
        CHECK(chdir("/files/folder") == 0 && pthread_join(thread, NULL) == 0 && getcwd(cwd, sizeof(cwd)) == cwd);
        CHECK(strcmp(cwd, "/files/folder") == 0 || strcmp(cwd, "/folder1/a-longer-name") == 0);
    }
    puts("ok");
    return 0;
}
