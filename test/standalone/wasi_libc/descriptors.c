// With an argument, the standard streams are a terminal. Without one, they are not. `/files` has some files.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <wasi/libc.h>

#ifdef __wasip3__
#include <arpa/inet.h>
#include <sys/socket.h>
#endif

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

static const char *const path = "/files/file-with-a-long-name-0.txt";

static int access_mode(int fd) {
    int flags = fcntl(fd, F_GETFL);
    CHECK(flags != -1);
    return flags & O_ACCMODE;
}

/// Programs find out with `F_GETFD` whether a descriptor is open.
static void check_open(int fd) {
    CHECK(fcntl(fd, F_GETFD) == FD_CLOEXEC && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0);
    CHECK_FAILS(fcntl(fd, 12345), EINVAL);
}

static void check_not_open(int fd) {
    struct flock lock = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
    CHECK_FAILS(fcntl(fd, F_GETFD), EBADF);
    CHECK_FAILS(fcntl(fd, F_SETFD, FD_CLOEXEC), EBADF);
    CHECK_FAILS(fcntl(fd, F_GETFL), EBADF);
    CHECK_FAILS(fcntl(fd, F_SETFL, 0), EBADF);
    CHECK_FAILS(fcntl(fd, F_SETFL, -1), EBADF);
    CHECK_FAILS(fcntl(fd, F_SETLK, &lock), EBADF);
    CHECK_FAILS(fcntl(fd, 12345), EBADF);
}

static void check_content(int fd) {
    char buffer[8];
    CHECK(lseek(fd, 0, SEEK_SET) == 0 && read(fd, buffer, sizeof(buffer)) == 5 && memcmp(buffer, "hello", 5) == 0);
}

static void test_terminal(int is_terminal) {
    for (int fd = 0; fd < 3; fd++) {
        struct stat info;
        errno = 0;
        CHECK(isatty(fd) == is_terminal && errno == (is_terminal ? 0 : ENOTTY));
        CHECK(fstat(fd, &info) == 0 && S_ISCHR(info.st_mode) == is_terminal);
    }
}

static void test_access_modes(void) {
    static const int modes[] = {O_RDONLY, O_WRONLY, O_RDWR};
    for (int i = 0; i < 3; i++) {
        int fd = open(path, modes[i]);
        CHECK(fd >= 0 && access_mode(fd) == modes[i]);
        // It ignores flags that do not exist.
        CHECK(fcntl(fd, F_SETFL, O_APPEND | 0x7fe0) == 0 && fcntl(fd, F_GETFL) == (modes[i] | O_APPEND));
        CHECK(close(fd) == 0);
    }
    int folder = open("/files", O_RDONLY | O_DIRECTORY);
    CHECK(folder >= 0 && access_mode(folder) == O_RDONLY && close(folder) == 0);
    CHECK(access_mode(STDIN_FILENO) == O_RDONLY);
    CHECK(access_mode(STDOUT_FILENO) == O_WRONLY && access_mode(STDERR_FILENO) == O_WRONLY);
}

/// Files never wait, but programs such as the tests of CPython read the flag again.
static void test_nonblock(void) {
    int fd = open(path, O_RDWR), other = open(path, O_WRONLY | O_NONBLOCK), on = 1, off = 0;
    CHECK(fd >= 0 && fcntl(fd, F_GETFL) == O_RDWR);
    CHECK(other >= 0 && fcntl(other, F_GETFL) == (O_WRONLY | O_NONBLOCK));
    CHECK(fcntl(fd, F_SETFL, O_NONBLOCK) == 0 && fcntl(fd, F_GETFL) == (O_RDWR | O_NONBLOCK));
    // Unlike `O_APPEND`, this does not move writes to the end.
    CHECK(write(fd, "hel", 3) == 3 && lseek(fd, 0, SEEK_CUR) == 3 && write(fd, "lo", 2) == 2);
    check_content(fd);
    CHECK(fcntl(fd, F_SETFL, O_APPEND | O_NONBLOCK) == 0);
    CHECK(fcntl(fd, F_GETFL) == (O_RDWR | O_APPEND | O_NONBLOCK));
    CHECK(fcntl(fd, F_SETFL, 0) == 0 && fcntl(fd, F_GETFL) == O_RDWR);
    CHECK(ioctl(fd, FIONBIO, &on) == 0 && fcntl(fd, F_GETFL) == (O_RDWR | O_NONBLOCK));
    CHECK(ioctl(fd, FIONBIO, &off) == 0 && fcntl(fd, F_GETFL) == O_RDWR);
    CHECK(close(fd) == 0 && close(other) == 0);
}

static void test_is_open(void) {
    // The first folder has the descriptor 3.
    for (int fd = 0; fd < 4; fd++) check_open(fd);
    int file = open(path, O_RDONLY), other = open(path, O_WRONLY), folder = open("/files", O_RDONLY | O_DIRECTORY);
    CHECK(file >= 0 && other >= 0 && folder >= 0);
    check_open(file);
    check_open(other);
    check_open(folder);
    CHECK(close(folder) == 0);
    check_not_open(folder);
    CHECK(__wasilibc_fd_renumber(file, other) == 0);
    check_not_open(file);
    check_open(other);
    check_content(other);
    CHECK(close(other) == 0);
    check_not_open(other);
    check_not_open(-1);
    check_not_open(1000);
    check_not_open(2000000000);
}

#ifdef __wasip3__
static void test_sockets(void) {
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t len = sizeof(address);
    char byte = 0;
    int in = socket(AF_INET, SOCK_DGRAM, 0), out = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(in > 600 && out == in + 1);
    CHECK(bind(in, (struct sockaddr *)&address, len) == 0 && getsockname(in, (struct sockaddr *)&address, &len) == 0);
    CHECK(sendto(out, "x", 1, 0, (struct sockaddr *)&address, len) == 1);
    struct pollfd input = {.fd = in, .events = POLLIN};
    CHECK(poll(&input, 1, -1) == 1 && input.revents == POLLIN);
    CHECK(recv(in, &byte, 1, 0) == 1 && byte == 'x');
    check_open(in);
    CHECK(close(in) == 0 && close(out) == 0);
    check_not_open(in);
    CHECK_FAILS(recv(in, &byte, 1, 0), EBADF);
}
#endif

static void test_many(void) {
    static int fds[600];
    for (int i = 0; i < 600; i++) CHECK((fds[i] = open(path, O_RDONLY)) >= 0 && (i == 0 || fds[i] == fds[i - 1] + 1));
#ifdef __wasip3__
    test_sockets();
#endif
    for (int i = 0; i < 600; i++) check_content(fds[i]);
    CHECK(close(fds[300]) == 0);
    CHECK_FAILS(lseek(fds[300], 0, SEEK_CUR), EBADF);
    CHECK(open(path, O_RDONLY) == fds[300]);
    check_content(fds[300]);
    for (int i = 0; i < 600; i++) CHECK(close(fds[i]) == 0);
    CHECK_FAILS(close(fds[599]), EBADF);
}

static void test_close(int fd) {
    struct stat info;
    char byte;
#ifdef __wasip3__
    // This starts to read.
    struct pollfd input = {.fd = fd, .events = POLLIN};
    CHECK(poll(&input, 1, 0) >= 0);
#endif
    CHECK(close(fd) == 0);
    CHECK_FAILS(close(fd), EBADF);
    CHECK_FAILS(read(fd, &byte, 1), EBADF);
    CHECK_FAILS(write(fd, "x", 1), EBADF);
    CHECK_FAILS(fstat(fd, &info), EBADF);
    check_not_open(fd);
    errno = 0;
    CHECK(!isatty(fd) && errno == EBADF);
#ifdef __wasip3__
    CHECK(poll(&input, 1, 0) == 1 && input.revents == POLLNVAL);
    // On Preview 1, the host decides which descriptor is next. Here, it is the lowest one.
    CHECK(socket(AF_INET, SOCK_DGRAM, 0) == fd && close(fd) == 0);
    CHECK(open(path, O_RDWR) == fd);
    check_open(fd);
    check_content(fd);
    if (fd == STDOUT_FILENO) {
        // The file already has this content.
        CHECK(lseek(fd, 0, SEEK_SET) == 0 && fputs("hello", stdout) >= 0 && fflush(stdout) == 0);
        CHECK(lseek(fd, 0, SEEK_CUR) == 5);
        check_content(fd);
    }
#endif
}

int main(int argc, char **argv) {
    test_terminal(argc > 1);
    test_access_modes();
    test_many();
    test_is_open();
    test_nonblock();
    puts("ok");
    fflush(stdout);
    // The last one is for messages.
    for (int fd = 0; fd < 3; fd++) test_close(fd);
    return 0;
}
