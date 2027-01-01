// Closes the standard descriptors, and uses them and their streams again. `/files` is an empty folder.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            fprintf(stderr, "%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            exit(1); \
        } \
    } while (0)

#define CHECK_FAILS(call, error) \
    do { \
        errno = 0; \
        CHECK((call) == -1); \
        CHECK(errno == (error)); \
    } while (0)

static void write_file(const char *path, const char *content) {
    FILE *file = fopen(path, "w");
    CHECK(file != NULL && fputs(content, file) >= 0 && fclose(file) == 0);
}

static void check_file(const char *path, const char *expected) {
    char content[32];
    FILE *file = fopen(path, "r");
    CHECK(file != NULL);
    content[fread(content, 1, sizeof(content) - 1, file)] = 0;
    CHECK(fclose(file) == 0 && strcmp(content, expected) == 0);
}

static void check_closed(int fd) {
    char byte = 'x';
    struct stat info;
    CHECK_FAILS(close(fd), EBADF);
    CHECK_FAILS(read(fd, &byte, 1), EBADF);
    CHECK_FAILS(write(fd, &byte, 1), EBADF);
    CHECK_FAILS(fstat(fd, &info), EBADF);
    CHECK_FAILS(lseek(fd, 0, SEEK_CUR), EBADF);
    CHECK_FAILS(fcntl(fd, F_GETFL), EBADF);
    CHECK_FAILS(fcntl(fd, F_GETFD), EBADF);
    CHECK_FAILS(fcntl(fd, F_SETFD, FD_CLOEXEC), EBADF);
    CHECK(!isatty(fd) && errno == EBADF);
}

/// Standard streams that are open have no position. With these arguments, `lseek` calls `fd_tell`.
static void test_no_position(void) {
    for (int fd = STDIN_FILENO; fd <= STDERR_FILENO; fd++) {
        CHECK_FAILS(lseek(fd, 0, SEEK_CUR), ESPIPE);
        CHECK_FAILS(lseek(fd, 0, SEEK_SET), ESPIPE);
    }
}

/// With Preview 1, the next file that Wasmtime opens gets the descriptor of `file`, not 0.
static void test_freopen_after_fclose(void) {
    char line[16];
    FILE *file = fopen("/files/in", "w");
    CHECK(file != NULL && fputs("a file\n", file) >= 0);
    CHECK(fclose(stdin) == 0);
    CHECK(fclose(file) == 0);
    check_closed(STDIN_FILENO);
    for (int i = 0; i < 2; i++) {
        CHECK(freopen("/files/in", "r", stdin) == stdin);
        CHECK(fgets(line, sizeof(line), stdin) == line && strcmp(line, "a file\n") == 0 && getchar() == EOF);
        // Now the descriptor is still open.
        CHECK(freopen("/files/in", "r", stdin) == stdin && getchar() == 'a');
        int fd = fileno(stdin);
        CHECK(fcntl(fd, F_GETFD) == FD_CLOEXEC);
#ifndef __wasip1__
        CHECK(fd == STDIN_FILENO);
#endif
        CHECK(fclose(stdin) == 0);
        check_closed(fd);
        check_closed(STDIN_FILENO);
    }
}

/// Streams in memory have no descriptor.
static void test_memory_stream(void) {
    char text[] = "text";
    FILE *memory = fmemopen(text, 4, "r");
    CHECK(memory != NULL);
    CHECK(freopen("/files/in", "r", memory) == NULL && errno == EBADF);
}

/// Without a path, the standard streams stay open, and the next file gets another descriptor.
static void test_freopen_without_path(void) {
    char byte;
    CHECK(freopen(NULL, "wb", stdout) == stdout && freopen(NULL, "rb", stdin) == stdin);
    FILE *file = fopen("/files/other", "w");
    CHECK(file != NULL && fileno(file) > STDERR_FILENO);
    CHECK(printf("ok\n") == 3 && fflush(stdout) == 0 && fclose(file) == 0);
    check_file("/files/other", "");
    CHECK(read(STDIN_FILENO, &byte, 1) == 1 && byte == 's');
}

#ifndef __wasip1__
/// If `close` was used and not `fclose`, the streams use the file that gets their descriptor. As in POSIX, the next files
/// get the lowest ones. With Preview 1, Wasmtime uses the highest number that was closed.
static void test_reuse(void) {
    char text[16];
    CHECK(freopen("/files/in", "r", stdin) == stdin && fileno(stdin) == STDIN_FILENO);
    CHECK(freopen("/files/out", "w", stdout) == stdout && fileno(stdout) == STDOUT_FILENO);
    CHECK(close(STDIN_FILENO) == 0 && close(STDOUT_FILENO) == 0);
    CHECK(open("/files/in", O_RDONLY) == STDIN_FILENO);
    CHECK(open("/files/out", O_RDWR | O_CREAT, 0644) == STDOUT_FILENO);
    CHECK(open("/files/err", O_RDWR | O_CREAT, 0644) == STDERR_FILENO);
    CHECK(scanf("%15s", text) == 1 && strcmp(text, "a") == 0 && getchar() == ' ');
    CHECK(puts("hi") >= 0 && fflush(stdout) == 0 && fputs("error", stderr) >= 0);
    CHECK(pread(STDOUT_FILENO, text, sizeof(text), 0) == 3 && memcmp(text, "hi\n", 3) == 0);
    CHECK(pread(STDERR_FILENO, text, sizeof(text), 0) == 5 && memcmp(text, "error", 5) == 0);
    CHECK(open("/files/in", O_RDONLY) > STDERR_FILENO);
    CHECK(close(STDIN_FILENO) == 0 && close(STDOUT_FILENO) == 0);

    // The real standard input still has data.
    DIR *dir = opendir("/files");
    CHECK(dir != NULL && dirfd(dir) == STDIN_FILENO && readdir(dir) != NULL);
    CHECK(read(STDIN_FILENO, text, 1) == -1 && closedir(dir) == 0);
    CHECK(open("/dev/null", O_RDONLY) == STDIN_FILENO && read(STDIN_FILENO, text, 1) == 0);
    CHECK(close(STDIN_FILENO) == 0 && open("/dev/null", O_WRONLY) == STDIN_FILENO);
    CHECK_FAILS(read(STDIN_FILENO, text, 1), EBADF);
    CHECK(open("/dev/null", O_RDWR) == STDOUT_FILENO);
    struct pollfd output = {.fd = STDOUT_FILENO, .events = POLLIN | POLLOUT};
    CHECK(poll(&output, 1, 0) == 1 && output.revents == (POLLIN | POLLOUT));

    CHECK(close(STDIN_FILENO) == 0 && close(STDOUT_FILENO) == 0 && close(STDERR_FILENO) == 0);
    check_closed(STDIN_FILENO);
    // The program writes this when it exits. `build.zig` checks it.
    CHECK(open("/files/in", O_RDONLY) == STDIN_FILENO && open("/files/result", O_WRONLY | O_CREAT, 0644) == STDOUT_FILENO);
    CHECK(puts("from exit") >= 0);
}
#endif

int main(void) {
    test_no_position();
    write_file("/files/in", "a file\n");
    test_memory_stream();
    // The input is "standard input\n".
    test_freopen_without_path();
    test_freopen_after_fclose();
    CHECK(fclose(stdout) == 0);
    check_closed(STDOUT_FILENO);
    // From here on, only the exit code says whether it works.
    CHECK(close(STDERR_FILENO) == 0);
    check_closed(STDERR_FILENO);
    CHECK(fputs("lost", stderr) == EOF && errno == EBADF);
#ifndef __wasip1__
    test_reuse();
#endif
    return 0;
}
