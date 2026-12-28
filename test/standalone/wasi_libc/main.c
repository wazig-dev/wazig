#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            printf("%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            exit(1); \
        } \
    } while (0)

typedef struct {
    char *ptr;
    size_t len;
} String;

typedef struct {
    String *ptr;
    size_t len;
} StringList;

void *cabi_realloc(void *old_ptr, size_t old_len, size_t alignment, size_t new_len);
void environment_get_arguments(StringList *ret);
int open_missing_file(void);

// Every call after the first one uses the directory's descriptor again.
static void testDirectory(void) {
    static char seen[FILE_COUNT];
    int count = 0;
    DIR *dir = opendir("/files");
    CHECK(dir != NULL);
    for (struct dirent *entry; (entry = readdir(dir)) != NULL;) {
        int index;
        if (entry->d_name[0] == '.') continue;
        CHECK(sscanf(entry->d_name, "file-with-a-long-name-%d.txt", &index) == 1);
        CHECK(index < FILE_COUNT && !seen[index]);
        seen[index] = 1;
        count++;
        struct stat st;
        CHECK(fstatat(dirfd(dir), entry->d_name, &st, 0) == 0);
        CHECK(S_ISREG(st.st_mode) && st.st_size == 5);
    }
    CHECK(closedir(dir) == 0);
    CHECK(count == FILE_COUNT);
}

static void testFile(void) {
    char buffer[8];
    struct stat st;
    int fd = open("/files/file-with-a-long-name-0.txt", O_RDONLY);
    CHECK(fd >= 0);
    CHECK(fstat(fd, &st) == 0 && st.st_size == 5);
    CHECK(lseek(fd, 0, SEEK_END) == 5);
    CHECK(lseek(fd, -2, SEEK_END) == 3);
    CHECK(read(fd, buffer, sizeof(buffer)) == 2 && memcmp(buffer, "lo", 2) == 0);
    CHECK(fstat(fd, &st) == 0);
    struct pollfd priority = {.fd = fd, .events = POLLPRI};
    CHECK(poll(&priority, 1, 0) == -1 && errno == ENOSYS);
    struct flock lock = {.l_type = F_RDLCK};
    CHECK(fcntl(fd, F_SETLK, &lock) == -1 && errno == ENOTSUP);
    CHECK(close(fd) == 0);
}

// Bindings allocate with `cabi_realloc` and release with `free`, mixed with other allocations.
static void testAllocator(void) {
    enum { count = 64 };
    unsigned char *blocks[count] = {0};
    size_t sizes[count] = {0};
    for (unsigned i = 0; i < 20000; i++) {
        unsigned slot = (i * 7919) % count;
        for (size_t j = 0; j < sizes[slot]; j++) CHECK(blocks[slot][j] == (unsigned char)slot);
        free(blocks[slot]);
        size_t size = 1 + (i * 31) % 300;
        if (i % 3 == 0) {
            blocks[slot] = malloc(size);
        } else {
            size_t alignment = (size_t)1 << (i % 4);
            blocks[slot] = cabi_realloc(NULL, 0, alignment, size);
            CHECK((uintptr_t)blocks[slot] % alignment == 0);
            if (i % 5 == 0) {
                memset(blocks[slot], 0x55, size);
                blocks[slot] = cabi_realloc(blocks[slot], size, alignment, size * 2);
                CHECK((uintptr_t)blocks[slot] % alignment == 0);
                CHECK(blocks[slot][0] == 0x55 && blocks[slot][size - 1] == 0x55);
                size *= 2;
            }
        }
        CHECK(blocks[slot] != NULL);
        sizes[slot] = size;
        memset(blocks[slot], (int)slot, size);
    }
    for (unsigned i = 0; i < count; i++) free(blocks[i]);
    CHECK((uintptr_t)cabi_realloc(NULL, 0, 8, 0) == 8);
}

static void testArguments(int argc, char **argv) {
    for (int repeat = 0; repeat < 100; repeat++) {
        StringList args;
        environment_get_arguments(&args);
        CHECK(args.len == (size_t)argc);
        for (size_t i = 0; i < args.len; i++) {
            CHECK(args.ptr[i].len == strlen(argv[i]) && memcmp(args.ptr[i].ptr, argv[i], args.ptr[i].len) == 0);
            free(args.ptr[i].ptr);
        }
        free(args.ptr);
    }
}

int main(int argc, char **argv) {
    testDirectory();
    testFile();
    testAllocator();
    testArguments(argc, argv);
    CHECK(open_missing_file() == ENOENT);
    puts("ok");
    return 0;
}
