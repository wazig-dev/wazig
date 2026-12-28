#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            printf("%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            exit(1); \
        } \
    } while (0)

static void check_bytes(const unsigned char *buffer, size_t start, size_t end, unsigned char value) {
    for (size_t i = start; i < end; i++) CHECK(buffer[i] == value);
}

static void expect_error(int fd, int level, int option, socklen_t length, int error) {
    unsigned char buffer[32];
    memset(buffer, 0xa5, sizeof(buffer));
    socklen_t optlen = length;
    errno = 0;
    CHECK(getsockopt(fd, level, option, buffer, &optlen) == -1);
    CHECK(errno == error);
    CHECK(optlen == length);
    check_bytes(buffer, 0, sizeof(buffer), 0xa5);
}

static void test_sizes(int fd) {
    _Static_assert(sizeof(int) == 4, "test expects a four-byte int");

    expect_error(fd, SOL_SOCKET, SO_TYPE, 0, EINVAL);
    expect_error(fd, SOL_SOCKET, SO_TYPE, 1, EINVAL);

    int type = 0;
    socklen_t optlen = sizeof(type);
    CHECK(getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &optlen) == 0);
    CHECK(type == SOCK_STREAM && optlen == sizeof(type));

    unsigned char buffer[16];
    memset(buffer, 0xa5, sizeof(buffer));
    optlen = sizeof(buffer);
    CHECK(getsockopt(fd, SOL_SOCKET, SO_TYPE, buffer, &optlen) == 0);
    CHECK(optlen == sizeof(int));
    memcpy(&type, buffer, sizeof(type));
    CHECK(type == SOCK_STREAM);
    check_bytes(buffer, sizeof(type), sizeof(buffer), 0xa5);

    expect_error(fd, SOL_SOCKET, SO_RCVTIMEO, sizeof(struct timeval) - 1, EINVAL);

    unsigned char timeout_buffer[sizeof(struct timeval) + 8];
    memset(timeout_buffer, 0xa5, sizeof(timeout_buffer));
    optlen = sizeof(timeout_buffer);
    CHECK(getsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, timeout_buffer, &optlen) == 0);
    CHECK(optlen == sizeof(struct timeval));
    check_bytes(timeout_buffer, sizeof(struct timeval), sizeof(timeout_buffer), 0xa5);
}

static void test_error_order(int fd) {
    expect_error(-1, SOL_SOCKET, SO_TYPE, 1, EBADF);
    expect_error(fd, SOL_SOCKET, 0x7ffffffe, 1, EINVAL);
    expect_error(fd, SOL_SOCKET, 0x7ffffffe, sizeof(int), ENOPROTOOPT);
}

static void test_so_error(void) {
    int bound = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(bound >= 0);

    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    CHECK(bind(bound, (const struct sockaddr *)&address, sizeof(address)) == 0);
    socklen_t address_len = sizeof(address);
    CHECK(getsockname(bound, (struct sockaddr *)&address, &address_len) == 0);

    // `bound` does not listen, so the connection is refused. It stays open to keep its port.
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(fd >= 0);
    CHECK(fcntl(fd, F_SETFL, O_NONBLOCK) == 0);
    CHECK(connect(fd, (const struct sockaddr *)&address, sizeof(address)) == -1);
    int connect_error = errno;
    if (connect_error == EINPROGRESS || connect_error == EAGAIN) {
        struct pollfd pollfd = {.fd = fd, .events = POLLOUT};
        CHECK(poll(&pollfd, 1, 5000) == 1);
        CHECK(pollfd.revents & (POLLOUT | POLLERR | POLLHUP));
    }

    expect_error(fd, SOL_SOCKET, SO_ERROR, 1, EINVAL);

    int socket_error = 0;
    socklen_t optlen = sizeof(socket_error);
    CHECK(getsockopt(fd, SOL_SOCKET, SO_ERROR, &socket_error, &optlen) == 0);
    CHECK(optlen == sizeof(socket_error));
    // An error that `connect` has already returned is no longer pending.
    CHECK(socket_error != 0 || connect_error == ECONNREFUSED);
    CHECK(close(fd) == 0);
    CHECK(close(bound) == 0);
}

int main(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(fd >= 0);
    test_sizes(fd);
    test_error_order(fd);
    CHECK(close(fd) == 0);
    test_so_error();
    puts("ok");
    return 0;
}
