// While a thread waits for a file, another thread uses other paths. So they can't share memory for them, and if there is
// no memory left, paths still have to work. `/files` and `/folder1` are the same empty folder.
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

static void test_without_memory(void) {
    static char longer[600] = "/files/folder/";
    struct stat info;
    CHECK(chdir("/files/folder") == 0 && close(open("file", O_WRONLY | O_CREAT, 0666)) == 0);
    for (int i = 0; i < 250; i++) strcat(longer, "./");
    strcat(longer, "file");

    static void *volatile block;
    for (size_t size = 1 << 20; size > 0; size /= 2) while ((block = malloc(size)) != NULL);
    CHECK(stat("/files/folder/file", &info) == 0 && stat("file", &info) == 0 && access("../folder/file", F_OK) == 0);
    CHECK(stat(longer, &info) == 0);
    errno = 0;
    CHECK(stat(longer + strlen("/files/folder/"), &info) == -1 && errno == ENOMEM);
    CHECK(stat("missing", &info) == -1 && errno == ENOENT);
    CHECK(rename("file", "other") == 0 && unlink("other") == 0);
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

    test_without_memory();
    puts("ok");
    return 0;
}
