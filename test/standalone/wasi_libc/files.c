// Files, in an empty folder `/files`. On Preview 2, this tests the adapter for Preview 1.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ftw.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>
#include <wasi/api.h>
#include <wasi/libc.h>

// Standard output can be a file, so this prints to standard error.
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
    char buffer[64];
    int fd = open(path, O_RDONLY);
    CHECK(fd >= 0);
    ssize_t len = read(fd, buffer, sizeof(buffer) - 1);
    CHECK(len >= 0 && close(fd) == 0);
    buffer[len] = 0;
    if (strcmp(buffer, expected) != 0) {
        fprintf(stderr, "%s has '%s' instead of '%s'\n", path, buffer, expected);
        exit(1);
    }
}

static void check_write(int fd, const char *text) {
    CHECK(write(fd, text, strlen(text)) == (ssize_t)strlen(text));
}

static off_t position(int fd) {
    return lseek(fd, 0, SEEK_CUR);
}

static int appends(int fd) {
    int flags = fcntl(fd, F_GETFL);
    CHECK(flags != -1);
    return (flags & O_APPEND) != 0;
}

static void test_append(void) {
    const char *path = "/files/append";
    write_file(path, "12345");
    FILE *file = fopen(path, "a");
    CHECK(file != NULL && fputs("xx", file) >= 0 && ftell(file) == 7 && fclose(file) == 0);
    check_file(path, "12345xx");

    file = fopen(path, "a+");
    char buffer[8] = {0};
    CHECK(file != NULL && fread(buffer, 1, 2, file) == 2 && strcmp(buffer, "12") == 0);
    CHECK(fseek(file, 0, SEEK_SET) == 0 && fputs("y", file) >= 0 && fclose(file) == 0);
    check_file(path, "12345xxy");

    int fd = open(path, O_RDWR | O_APPEND);
    CHECK(fd >= 0 && appends(fd) && position(fd) == 0);
    check_write(fd, "a");
    CHECK(position(fd) == 9 && lseek(fd, 1, SEEK_SET) == 1);
    struct iovec parts[] = {{"b", 1}, {"", 0}, {"cd", 2}};
    ssize_t written = writev(fd, parts, 3);
    CHECK(written >= 1 && written <= 3 && position(fd) == 9 + written);
    CHECK(ftruncate(fd, 9) == 0);
    check_write(fd, "e");
    check_file(path, "12345xxyae");
#ifndef __wasip1__
    // With Preview 1, Wasmtime appends here, as Linux does. POSIX says that the offset counts.
    CHECK(pwrite(fd, "P", 1, 2) == 1 && position(fd) == 10);
    check_file(path, "12P45xxyae");
    CHECK(pwrite(fd, "3", 1, 2) == 1);
#endif

    // The flag can be cleared and set.
    CHECK(fcntl(fd, F_SETFL, 0) == 0 && !appends(fd) && lseek(fd, 0, SEEK_SET) == 0);
    check_write(fd, "0");
    CHECK(position(fd) == 1);
    CHECK(fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_APPEND) == 0 && appends(fd));
    check_write(fd, "f");
    check_file(path, "02345xxyaef");
    CHECK(close(fd) == 0);
    CHECK_FAILS(fcntl(fd, F_SETFL, O_APPEND), EBADF);
#ifdef __wasip3__
    CHECK(fcntl(STDOUT_FILENO, F_SETFL, O_APPEND) == 0 && appends(STDOUT_FILENO));
    CHECK(fcntl(STDOUT_FILENO, F_SETFL, 0) == 0 && !appends(STDOUT_FILENO));
    CHECK_FAILS(fcntl(STDIN_FILENO, F_SETFL, O_NONBLOCK), ENOTSUP);
#else
    CHECK_FAILS(fcntl(STDOUT_FILENO, F_SETFL, O_APPEND), EBADF);
#endif

    // The next file can get the same descriptor, but not the flag.
    fd = open(path, O_WRONLY);
    CHECK(fd >= 0 && !appends(fd));
    check_write(fd, "1");
    CHECK(close(fd) == 0);
    check_file(path, "12345xxyaef");

    // The end of the file is where another descriptor has put it.
    write_file(path, "1");
    int first = open(path, O_WRONLY | O_APPEND), second = open(path, O_RDWR | O_APPEND), third = open(path, O_WRONLY);
    CHECK(first >= 0 && second >= 0 && third >= 0);
    check_write(first, "a");
    check_write(second, "b");
    check_write(first, "c");
    check_write(third, "0");
    check_write(second, "d");
    CHECK(position(first) == 4 && position(second) == 5 && position(third) == 1);
    CHECK(pread(second, buffer, 5, 0) == 5 && memcmp(buffer, "0abcd", 5) == 0);
    CHECK(close(first) == 0 && close(second) == 0 && close(third) == 0);
}

static void test_renumber(void) {
    write_file("/files/from", "12345");
    write_file("/files/to", "12345");
    int from = open("/files/from", O_RDWR | O_APPEND), to = open("/files/to", O_RDWR);
    CHECK(from >= 0 && to >= 0 && lseek(from, 2, SEEK_SET) == 2);
    CHECK(__wasilibc_fd_renumber(from, to) == 0);
    CHECK_FAILS(write(from, "x", 1), EBADF);
    CHECK(position(to) == 2 && appends(to));
    check_write(to, "6");
    check_file("/files/from", "123456");
    check_file("/files/to", "12345");
    CHECK(__wasilibc_fd_renumber(to, to) == 0);
    CHECK_FAILS(__wasilibc_fd_renumber(from, to), EBADF);
    CHECK_FAILS(__wasilibc_fd_renumber(to, -1), EBADF);
    CHECK_FAILS(__wasilibc_fd_renumber(to, 100000), EBADF);
    CHECK(close(to) == 0);
}

static void test_freopen(void) {
    FILE *file = fopen("/files/first", "w");
    CHECK(file != NULL && fputs("one", file) >= 0);
    CHECK(freopen("/files/second", "w", file) == file && fputs("two", file) >= 0 && fclose(file) == 0);
    check_file("/files/first", "one");
    check_file("/files/second", "two");

    // Without a path, only the mode changes.
    file = fopen("/files/first", "r+");
    CHECK(file != NULL && freopen(NULL, "a", file) == file && fputs("+", file) >= 0);
    CHECK(freopen(NULL, "r+", file) == file && fseek(file, 0, SEEK_SET) == 0 && fputs("O", file) >= 0);
    CHECK(fclose(file) == 0);
    check_file("/files/first", "One+");

    // Standard output stays open, and `main` prints to it later.
    CHECK(freopen(NULL, "ab", stdout) == stdout && freopen(NULL, "wb", stdout) == stdout);
    file = fopen("/files/second", "w");
    CHECK(file != NULL && fileno(file) > STDERR_FILENO && fclose(file) == 0);

    file = fopen("/files/first", "r");
    CHECK(file != NULL && freopen("/files/missing", "r", file) == NULL);
}

static int visited;

static int visit(const char *path, const struct stat *info, int type, struct FTW *ftw) {
    visited++;
    return 0;
}

static void test_inode_numbers(void) {
    struct stat first, other;
    CHECK(mkdir("/files/tree", 0777) == 0 && mkdir("/files/tree/a", 0777) == 0 && mkdir("/files/tree/a/b", 0777) == 0);
    write_file("/files/tree/a/file", "1");
    write_file("/files/tree/a/b/file", "2");

    int fd = open("/files/tree/a/file", O_WRONLY);
    CHECK(fd >= 0 && fstat(fd, &first) == 0 && first.st_ino != 0 && close(fd) == 0);
    CHECK(stat("/files/tree/a/file", &other) == 0);
    CHECK(other.st_ino == first.st_ino && other.st_dev == first.st_dev);
    CHECK(stat("/files/tree/a/b/file", &other) == 0);
    CHECK(other.st_ino != first.st_ino && other.st_dev == first.st_dev);
    CHECK(symlink("file", "/files/tree/a/link") == 0);
    CHECK(stat("/files/tree/a/link", &other) == 0 && other.st_ino == first.st_ino);
    CHECK(lstat("/files/tree/a/link", &other) == 0 && other.st_ino != first.st_ino);

    DIR *dir = opendir("/files/tree/a");
    CHECK(dir != NULL);
    int found = 0;
    for (struct dirent *entry; (entry = readdir(dir));) {
        if (strcmp(entry->d_name, "file") == 0) found += entry->d_ino == first.st_ino;
        if (strcmp(entry->d_name, "link") == 0) found += entry->d_ino == other.st_ino;
    }
    CHECK(found == 2 && closedir(dir) == 0);

    // This stops at a folder that it has seen before.
    CHECK(nftw("/files/tree", visit, 4, FTW_PHYS) == 0 && visited == 6);
    visited = 0;
    CHECK(nftw("/files/tree", visit, 4, FTW_PHYS | FTW_DEPTH | FTW_MOUNT) == 0 && visited == 6);
}

static void check_data(int fd, off_t offset, const char *expected, size_t size) {
    char *data = malloc(size + 1);
    size_t len = 0;
    for (ssize_t count; len < size && (count = pread(fd, data + len, size - len, offset + len)) > 0;) len += count;
    CHECK(len == size && memcmp(data, expected, size) == 0);
    free(data);
}

/// The host accepts 4096 bytes at once.
static void test_large_writes(void) {
    static char data[(1 << 20) + 1];
    static const size_t sizes[] = {4095, 4096, 4097, 65536, sizeof(data)};
    for (size_t i = 0; i < sizeof(data); i++) data[i] = i * 7 + i / 251;
    for (int i = 0; i < 5; i++) {
        size_t size = sizes[i];
        int fd = open("/files/large", O_RDWR | O_CREAT | O_TRUNC, 0666);
        CHECK(fd >= 0 && write(fd, data, size) == (ssize_t)size && position(fd) == (off_t)size);
        CHECK(pwrite(fd, data, size, size + 1) == (ssize_t)size && position(fd) == (off_t)size);
        check_data(fd, 0, data, size);
        check_data(fd, size + 1, data, size);
        CHECK(fcntl(fd, F_SETFL, O_APPEND) == 0 && write(fd, data, size) == (ssize_t)size);
        CHECK(position(fd) == (off_t)(3 * size + 1));
        check_data(fd, 2 * size + 1, data, size);
#ifndef __wasip1__
        // Wasmtime's Preview 1 only writes the first part.
        CHECK(ftruncate(fd, 0) == 0);
        struct iovec parts[] = {{data, size / 3}, {data + size / 3, size - size / 3}, {data, size}};
        CHECK(writev(fd, parts, 3) == (ssize_t)(2 * size));
        check_data(fd, 0, data, size);
        check_data(fd, size, data, size);
#endif
        CHECK(close(fd) == 0);
    }
}

static void test_paths(void) {
    struct stat info;
    // Not valid UTF-8: a Latin-1 character, a character that is too short, a longer form of '/', a surrogate,
    // and one after the last character.
    static const char *const invalid[] = {"\xe9", "a\xe2\x82", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80"};
    for (int i = 0; i < 5; i++) {
        char path[32];
        snprintf(path, sizeof(path), "/files/%s", invalid[i]);
        CHECK_FAILS(open(path, O_RDONLY), EILSEQ);
        CHECK_FAILS(stat(path, &info), EILSEQ);
        CHECK_FAILS(mkdir(path, 0777), EILSEQ);
        CHECK_FAILS(rename("/files/first", path), EILSEQ);
        CHECK_FAILS(symlink(invalid[i], "/files/link"), EILSEQ);
    }
    static const char *const valid[] = {"\xc3\xa9", "\xe2\x82\xac", "\xed\x9f\xbf", "\xf0\x9f\x98\x80", "\xf4\x8f\xbf\xbf"};
    for (int i = 0; i < 5; i++) {
        char path[32];
        snprintf(path, sizeof(path), "/files/%s", valid[i]);
        write_file(path, "x");
        check_file(path, "x");
        CHECK(unlink(path) == 0);
    }
}

/// Libc looks for the folders when it uses the first path. On Preview 1, closed folders are gone.
static void test_closed_folders(void) {
    CHECK(close(4) == 0 && close(6) == 0);
    int fd = openat(3, "opened-first", O_WRONLY | O_CREAT, 0666);
    CHECK(fd >= 0 && access("/files/opened-first", F_OK) == 0 && access("/folder2", F_OK) == 0);
    CHECK(access("/folder40", F_OK) == 0 && access("/dev/null", F_OK) == 0 && close(fd) == 0);
}

static void test_links(void) {
    struct stat first, other;
    CHECK(mkdir("/files/links", 0777) == 0 && chdir("/files/links") == 0);
    write_file("first", "x");
    CHECK(linkat(AT_FDCWD, "first", AT_FDCWD, "second", 0) == 0);
    CHECK(linkat(AT_FDCWD, "/files/links/second", AT_FDCWD, "/files/links/third", 0) == 0);
    CHECK(link("third", "fourth") == 0);
    CHECK(stat("first", &first) == 0 && stat("fourth", &other) == 0 && other.st_ino == first.st_ino);
    CHECK_FAILS(linkat(AT_FDCWD, "missing", AT_FDCWD, "fifth", 0), ENOENT);
    CHECK_FAILS(linkat(AT_FDCWD, "first", AT_FDCWD, "/missing/fifth", 0), ENOENT);
    CHECK_FAILS(linkat(AT_FDCWD, "first", AT_FDCWD, "second", 0), EEXIST);
}

static void test_error_codes(void) {
    CHECK(mkdir("/files/folder", 0777) == 0 && mkdir("/files/folder/inner", 0777) == 0);
    CHECK(mkdir("/files/other", 0777) == 0);
    CHECK_FAILS(mkdir("/files/folder", 0777), EEXIST);
    CHECK_FAILS(symlink("folder", "/files/other"), EEXIST);
    CHECK_FAILS(unlink("/files/folder"), EISDIR);
    CHECK_FAILS(rmdir("/files/folder"), ENOTEMPTY);
    CHECK_FAILS(rename("/files/other", "/files/folder"), ENOTEMPTY);
    CHECK_FAILS(unlink("/files/missing"), ENOENT);
    CHECK_FAILS(link("/files/missing", "/files/link"), ENOENT);
    CHECK_FAILS(utimensat(AT_FDCWD, "/files/missing", NULL, 0), ENOENT);
    // This tries `unlink` first, and then depends on its error.
    CHECK_FAILS(remove("/files/folder"), ENOTEMPTY);
    CHECK(remove("/files/folder/inner") == 0 && remove("/files/folder") == 0 && remove("/files/other") == 0);
}

static void check_chdir(const char *path, const char *expected) {
    char cwd[64];
    CHECK(chdir(path) == 0 && getcwd(cwd, sizeof(cwd)) == cwd && strcmp(cwd, expected) == 0);
}

static void check_chdir_fails(const char *path, int error) {
    char before[64], after[64];
    CHECK(getcwd(before, sizeof(before)) == before);
    CHECK_FAILS(chdir(path), error);
    CHECK(getcwd(after, sizeof(after)) == after && strcmp(after, before) == 0);
}

static void test_chdir(void) {
    CHECK(mkdir("/files/cwd", 0777) == 0 && mkdir("/files/cwd/inner", 0777) == 0);
    write_file("/files/cwd/file", "x");
    CHECK(symlink("file", "/files/cwd/file-link") == 0 && symlink("inner", "/files/cwd/folder-link") == 0);
    check_chdir_fails("/files/cwd/file", ENOTDIR);
    check_chdir_fails("/files/missing", ENOENT);
    check_chdir("/files/cwd", "/files/cwd");

    static const char *const files[] = {
        "file", "./file", "file/", "file/x", "file-link", "file-link/", "inner/../file", "/files/cwd/file-link",
    };
    for (int i = 0; i < 8; i++) check_chdir_fails(files[i], ENOTDIR);
    check_chdir_fails("missing", ENOENT);
    check_chdir_fails("missing/", ENOENT);
    check_file("file", "x");

    // As in wasi-libc, `getcwd` keeps symbolic links, and an empty path is the current folder.
    check_chdir("folder-link", "/files/cwd/folder-link");
    check_chdir("", "/files/cwd/folder-link");
    check_chdir("..", "/files/cwd/folder-link/..");
    check_file("file", "x");
    check_chdir("/files/cwd/inner/", "/files/cwd/inner");
    check_chdir_fails("../file", ENOTDIR);

    // Paths still work if a folder that the program has left is removed.
    CHECK(mkdir("a", 0777) == 0 && mkdir("a/b", 0777) == 0);
    check_chdir("a/b", "/files/cwd/inner/a/b");
    check_chdir("../..", "/files/cwd/inner");
    CHECK(rmdir("a/b") == 0 && access("a", F_OK) == 0 && access("../inner/a", F_OK) == 0);
    check_chdir("a//./../a", "/files/cwd/inner/a");
    check_chdir("../../../../folder2/cwd/./inner/a/..", "/folder2/cwd/./inner");
    CHECK(mkdir("..b", 0777) == 0 && mkdir("c..", 0777) == 0);
    check_chdir("..b", "/folder2/cwd/./inner/..b");
    check_chdir("../c../", "/folder2/cwd/./inner/c..");
    CHECK_FAILS(rmdir("./."), EINVAL);
    check_chdir_fails("../missing/..", ENOENT);
    check_chdir_fails("missing/../..", ENOENT);
    check_chdir_fails("../../file/..", ENOTDIR);

    // A `..` after a symbolic link is the parent of its target.
    CHECK(chdir("/files/cwd") == 0 && mkdir("other", 0777) == 0 && symlink("../inner/a", "other/link") == 0);
    check_chdir("other/link/..", "/files/cwd/other/link/..");
    CHECK(access("..b", F_OK) == 0);
    check_chdir("..b/../..", "/files/cwd/other/link/../..");
    check_file("file", "x");
    check_chdir("other/../inner", "/files/cwd/other/link/../../inner");
    CHECK(access("c..", F_OK) == 0);
    // There is no `/`. All other tests use absolute paths.
    check_chdir_fails("/", ENOENT);
}

static void check_access_mode(const char *path, int flags) {
    int fd = open(path, flags);
    CHECK(fd >= 0 && (fcntl(fd, F_GETFL) & (O_ACCMODE | O_APPEND)) == flags && !isatty(fd) && close(fd) == 0);
}

static void test_access_modes(void) {
    const char *path = "/files/mode";
    char byte;
    int fd = open(path, O_WRONLY | O_CREAT, 0666);
    CHECK(fd >= 0);
    check_write(fd, "12345");
    CHECK_FAILS(read(fd, &byte, 1), EBADF);
    CHECK_FAILS(pread(fd, &byte, 1, 0), EBADF);
    CHECK(close(fd) == 0);
    for (int i = 0; i < 2; i++) {
        fd = open(path, i == 0 ? O_RDONLY : O_RDONLY | O_APPEND);
        CHECK(fd >= 0);
        CHECK_FAILS(write(fd, "x", 1), EBADF);
        CHECK_FAILS(pwrite(fd, "x", 1, 0), EBADF);
        CHECK(read(fd, &byte, 1) == 1 && byte == '1' && close(fd) == 0);
    }
    check_file(path, "12345");

    const char *const paths[] = {path, "/dev/null"};
    for (int i = 0; i < 2; i++) {
        check_access_mode(paths[i], O_RDONLY);
        check_access_mode(paths[i], O_WRONLY);
        check_access_mode(paths[i], O_WRONLY | O_APPEND);
        check_access_mode(paths[i], O_RDWR);
    }
    check_access_mode("/files", O_RDONLY);
}

/// In folders that the program opened itself, `openat` and `faccessat` have to work as in `/files`.
static void test_opened_folders(void) {
    static const int flags[] = {O_RDONLY | O_DIRECTORY, O_SEARCH | O_DIRECTORY};
    CHECK(mkdir("/files/opened", 0777) == 0 && mkdir("/files/opened/inner", 0777) == 0);
    for (int i = 0; i < 4; i++) {
        char buffer[8];
        int folder = open("/files/opened", flags[i % 2]);
        int inner = openat(folder, "inner", flags[i / 2]);
        CHECK(folder >= 0 && inner >= 0);
        int fd = openat(inner, "file", O_WRONLY | O_CREAT | O_TRUNC, 0666);
        CHECK(fd >= 0);
        check_write(fd, "12345");
        CHECK(close(fd) == 0);
        fd = openat(inner, "file", O_RDWR);
        CHECK(fd >= 0 && ftruncate(fd, 4) == 0 && read(fd, buffer, 8) == 4);
        check_write(fd, "67");
        CHECK(close(fd) == 0);
        fd = openat(inner, "file", O_RDONLY);
        CHECK(fd >= 0 && read(fd, buffer, 8) == 6 && memcmp(buffer, "123467", 6) == 0);
        CHECK_FAILS(write(fd, "x", 1), EBADF);
        CHECK(faccessat(inner, "file", R_OK | W_OK, 0) == 0 && faccessat(folder, "inner", R_OK | W_OK, 0) == 0);
        CHECK_FAILS(faccessat(inner, "missing", W_OK, 0), ENOENT);
        CHECK(close(fd) == 0 && close(inner) == 0 && close(folder) == 0);
    }
}

/// Each write to `/dev/full` fails. Only Linux has this file.
static void test_full_disk(void) {
    static char data[10000];
    for (int i = 0; i < 2; i++) {
        int fd = open("/dev/full", i == 0 ? O_WRONLY : O_WRONLY | O_APPEND);
        if (fd == -1 && errno == ENOENT) return;
        CHECK(fd >= 0);
        CHECK_FAILS(write(fd, data, 1), ENOSPC);
        CHECK_FAILS(write(fd, data, sizeof(data)), ENOSPC);
        CHECK_FAILS(pwrite(fd, data, 1, 0), ENOSPC);
        CHECK(close(fd) == 0);
    }
}

/// `build.zig` gives the folder these names, too.
static void test_folders(void) {
    write_file("/files/shared", "x");
    for (int i = 1; i <= 40; i++) {
        char path[32];
        snprintf(path, sizeof(path), "/folder%d/shared", i);
#ifdef __wasip1__
        // `test_closed_folders` has closed these.
        if (i == 1 || i == 3) {
            CHECK_FAILS(open(path, O_RDONLY), ENOENT);
            continue;
        }
#endif
        check_file(path, "x");
    }
}

static void test_many_files(void) {
    int fds[300];
    write_file("/files/many", "12345");
    for (int i = 0; i < 300; i++) {
        fds[i] = open("/files/many", O_RDWR);
        CHECK(fds[i] >= 0);
    }
    for (int i = 0; i < 300; i++) CHECK(lseek(fds[i], i, SEEK_SET) == i);
    CHECK(lseek(fds[299], 1, SEEK_SET) == 1);
    check_write(fds[299], "x");
    check_file("/files/many", "1x345");
    CHECK(position(fds[299]) == 2);
    for (int i = 0; i < 300; i++) CHECK((i == 299 || position(fds[i]) == i) && close(fds[i]) == 0);
    CHECK_FAILS(close(fds[299]), EBADF);
}

#ifndef __wasip3__
static __wasi_subscription_t clock_subscription(__wasi_clockid_t clock, uint64_t timeout) {
    return (__wasi_subscription_t){
        .userdata = 1,
        .u = {.tag = __WASI_EVENTTYPE_CLOCK, .u.clock = {.id = clock, .timeout = timeout}},
    };
}

static __wasi_subscription_t fd_subscription(__wasi_eventtype_t type, int fd) {
    return (__wasi_subscription_t){.userdata = 2, .u = {.tag = type, .u.fd_read.file_descriptor = fd}};
}

/// Only the second subscription is ready.
static __wasi_event_t poll_second(__wasi_subscription_t second) {
    __wasi_subscription_t subscriptions[] = {
        clock_subscription(__WASI_CLOCKID_MONOTONIC, 3600000000000), // an hour
        second,
    };
    __wasi_event_t events[2];
    __wasi_size_t count;
    subscriptions[1].userdata = 2;
    CHECK(__wasi_poll_oneoff(subscriptions, events, 2, &count) == 0 && count == 1);
    CHECK(events[0].userdata == 2 && events[0].error == 0 && events[0].type == second.u.tag);
    return events[0];
}

/// `poll` does not use this function on Preview 2.
static void test_poll_oneoff(void) {
    write_file("/files/poll", "12345");
    int fd = open("/files/poll", O_RDWR), available = -1;
    CHECK(fd >= 0 && lseek(fd, 2, SEEK_SET) == 2);
    poll_second(clock_subscription(__WASI_CLOCKID_REALTIME, 20000000));
    CHECK(poll_second(fd_subscription(__WASI_EVENTTYPE_FD_READ, STDIN_FILENO)).fd_readwrite.nbytes > 0);
    poll_second(fd_subscription(__WASI_EVENTTYPE_FD_WRITE, STDOUT_FILENO));
    poll_second(fd_subscription(__WASI_EVENTTYPE_FD_WRITE, fd));
    __wasi_event_t event = poll_second(fd_subscription(__WASI_EVENTTYPE_FD_READ, fd));
    CHECK(event.fd_readwrite.nbytes > 0 && event.fd_readwrite.flags == 0);
    CHECK(ioctl(fd, FIONREAD, &available) == 0);
#ifdef __wasip2__
    // Wasmtime's Preview 1 does not know how much there is.
    CHECK(event.fd_readwrite.nbytes == 3 && available == 3);
#endif
    CHECK(lseek(fd, 0, SEEK_END) == 5);
    event = poll_second(fd_subscription(__WASI_EVENTTYPE_FD_READ, fd));
    CHECK(event.fd_readwrite.flags == __WASI_EVENTRWFLAGS_FD_READWRITE_HANGUP);

    CHECK(close(fd) == 0);
    __wasi_subscription_t closed = fd_subscription(__WASI_EVENTTYPE_FD_READ, fd);
    __wasi_size_t count;
    CHECK(__wasi_poll_oneoff(&closed, &event, 1, &count) == __WASI_ERRNO_BADF);
    CHECK(__wasi_poll_oneoff(&closed, &event, 0, &count) == __WASI_ERRNO_INVAL);
}
#endif

static void test_arguments(int argc, char **argv) {
    // `build.zig` passes more than fits into the adapter's memory: 150 long arguments, and the numbers from 1 to
    // 40000.
    CHECK(argc == 40151);
    for (int i = 1; i <= 150; i++) CHECK(strlen(argv[i]) == 1000 && strspn(argv[i], "0") == 1000);
    for (int i = 1; i <= 40000; i++) CHECK(atoi(argv[150 + i]) == i);
}

/// The other end of standard output is closed after 6000 bytes.
static int test_closed_pipe(void) {
    static char data[1 << 20];
    ssize_t written = write(STDOUT_FILENO, data, sizeof(data));
    CHECK(written >= 6000 && written < (ssize_t)sizeof(data));
    CHECK(write(STDOUT_FILENO, data, sizeof(data)) == -1);
    fputs("ok\n", stderr);
    return 0;
}

/// The input is "standard input\n".
static void test_standard_streams(void) {
    char line[32];
    CHECK(fgets(line, sizeof(line), stdin) == line && strcmp(line, "standard input\n") == 0);
    write_file("/files/in", "a file\n");
    CHECK(freopen("/files/in", "r", stdin) == stdin);
    struct pollfd input = {.fd = STDIN_FILENO, .events = POLLIN};
    CHECK(poll(&input, 1, -1) == 1 && input.revents == POLLIN);
    CHECK(fgets(line, sizeof(line), stdin) == line && strcmp(line, "a file\n") == 0);
    CHECK(lseek(STDIN_FILENO, 2, SEEK_SET) == 2 && read(STDIN_FILENO, line, 4) == 4 && memcmp(line, "file", 4) == 0);
    CHECK(fclose(stdin) == 0);
    CHECK_FAILS(read(STDIN_FILENO, line, 1), EBADF);

    CHECK(freopen("/files/out", "w", stdout) == stdout && !isatty(STDOUT_FILENO));
    CHECK(puts("one") >= 0 && fflush(stdout) == 0);
    check_write(STDOUT_FILENO, "two\n");
    struct stat info;
    CHECK(fstat(STDOUT_FILENO, &info) == 0 && S_ISREG(info.st_mode) && info.st_size == 8);
    CHECK(freopen("/files/out", "a", stdout) == stdout && puts("three") >= 0 && fclose(stdout) == 0);
    CHECK_FAILS(write(STDOUT_FILENO, "x", 1), EBADF);
    check_file("/files/out", "one\ntwo\nthree\n");

    CHECK(freopen("/files/err", "w", stderr) == stderr && !isatty(STDERR_FILENO));
    CHECK(fputs("four\n", stderr) >= 0);
    check_file("/files/err", "four\n");
}

static void check_not_free(const void *used) {
    for (size_t size = 1; size <= 65536; size *= 2) {
        char *memory = malloc(size);
        CHECK(memory != NULL && ((const char *)used < memory || (const char *)used >= memory + size));
    }
}

/// `stdin` and `stdout` are closed already. They are static variables, so programs can still use them.
static void test_closed_standard_streams(void) {
    char line[8];
    CHECK_FAILS(fclose(stdin), EBADF);
    CHECK_FAILS(fclose(stdout), EBADF);
    CHECK(fgetc(stdin) == EOF && ferror(stdin));
    CHECK(fputs("lost", stdout) >= 0);
    CHECK_FAILS(fflush(NULL), EBADF);
    CHECK(freopen(NULL, "r", stdin) == NULL && errno == EBADF);

    write_file("/files/in", "one\ntwo");
    CHECK(freopen("/files/in", "r", stdin) == stdin);
#ifndef __wasip1__
    // With Preview 1, Wasmtime can't move a file to a descriptor that is closed.
    CHECK(fileno(stdin) == STDIN_FILENO);
#endif
    CHECK(fgets(line, sizeof(line), stdin) == line && strcmp(line, "one\n") == 0);
    // This allocates memory, which the stream keeps.
    size_t len;
    char *last = fgetln(stdin, &len);
    CHECK(last != NULL && len == 3 && memcmp(last, "two", 3) == 0);
    CHECK(fclose(stdin) == 0);
    check_not_free(stdin);
    check_not_free(last);

    // This closes the stream, too.
    CHECK(freopen("/files/in", "r", stdin) == stdin);
    int fd = fileno(stdin);
    CHECK(freopen("/files/missing", "r", stdin) == NULL && errno == ENOENT);
    CHECK_FAILS(read(fd, line, 1), EBADF);
    check_not_free(stdin);
    check_not_free(last);
    CHECK(freopen("/files/in", "r", stdin) == stdin);
    CHECK(fgets(line, sizeof(line), stdin) == line && strcmp(line, "one\n") == 0);

    CHECK(freopen("/files/out", "w", stdout) == stdout);
#ifndef __wasip1__
    CHECK(fileno(stdout) == STDOUT_FILENO);
#endif
    CHECK(puts("five") >= 0 && fclose(stdout) == 0);
    check_file("/files/out", "five\n");
    CHECK(fflush(NULL) == 0);

    // Another file can get the descriptor of a stream, but not what is written to the stream.
    CHECK(freopen("/files/missing/out", "w", stdout) == NULL);
    int others[3];
    for (int i = 0; i < 3; i++) CHECK((others[i] = open("/files/other", O_RDWR | O_CREAT, 0666)) >= 0);
    CHECK_FAILS(fileno(stdout), EBADF);
    CHECK(fputs("lost", stdout) >= 0);
    CHECK_FAILS(fflush(stdout), EBADF);
    check_file("/files/other", "");
    // The stream does not take the descriptor back.
    CHECK(freopen("/files/out", "w", stdout) == stdout && puts("six") >= 0);
    for (int i = 0; i < 3; i++) CHECK(pwrite(others[i], "x", 1, i) == 1);
    CHECK(fclose(stdout) == 0);
    check_file("/files/other", "xxx");
    check_file("/files/out", "six\n");
}

#ifdef REACTOR
__attribute__((export_name("test-files")))
#endif
int test_files(void) {
    test_closed_folders();
    test_append();
    test_renumber();
    test_freopen();
    test_inode_numbers();
    test_large_writes();
    test_paths();
    test_error_codes();
    test_links();
    test_chdir();
    test_access_modes();
    test_opened_folders();
    test_full_disk();
    test_folders();
    test_many_files();
#ifndef __wasip3__
    test_poll_oneoff();
#endif
    puts("ok");
    fflush(stdout);
    test_standard_streams();
    test_closed_standard_streams();
    return 0;
}

#ifndef REACTOR
int main(int argc, char **argv) {
    if (argc == 1) return test_closed_pipe();
    test_arguments(argc, argv);
    return test_files();
}
#endif