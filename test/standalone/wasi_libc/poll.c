#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            printf("%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            exit(1); \
        } \
    } while (0)

// Programs that use sockets have another `poll`. This socket never has input, and -1 is ignored.
static int udp_socket = -1;

static int invalid_fd(void) {
    int fd = open("/files", O_RDONLY | O_DIRECTORY);
    CHECK(fd >= 0 && close(fd) == 0);
    return fd;
}

static int stdin_events(int timeout) {
    struct pollfd fds[] = {{.fd = STDIN_FILENO, .events = POLLIN}, {.fd = udp_socket, .events = POLLIN}};
    int ready = poll(fds, 2, timeout);
    CHECK(ready == (fds[0].revents != 0) && fds[1].revents == 0);
    return fds[0].revents;
}

static void test_files(int file, int directory) {
    // A file is ready at once, also if nothing else is.
    struct pollfd fds[] = {
        {.fd = file, .events = POLLIN | POLLOUT},
        {.fd = STDIN_FILENO, .events = POLLIN},
        {.fd = directory, .events = POLLIN},
        {.fd = STDOUT_FILENO, .events = POLLOUT},
        {.fd = udp_socket, .events = POLLIN},
        {.fd = file, .events = 0},
    };
    CHECK(poll(fds, 6, -1) == 3);
    CHECK(fds[0].revents == (POLLIN | POLLOUT) && fds[1].revents == 0 && fds[2].revents == POLLIN);
    CHECK(fds[3].revents == POLLOUT && fds[4].revents == 0 && fds[5].revents == 0);

    struct pollfd invalid = {.fd = invalid_fd(), .events = 0};
    CHECK(poll(&invalid, 1, -1) == 1 && invalid.revents == POLLNVAL);
}

static void test_select(int file) {
    fd_set read_set, write_set, error_set;
    FD_ZERO(&read_set);
    FD_ZERO(&write_set);
    FD_ZERO(&error_set);
    FD_SET(STDIN_FILENO, &read_set);
    FD_SET(file, &read_set);
    FD_SET(STDOUT_FILENO, &write_set);
    FD_SET(file, &error_set);
    CHECK(select(file + 1, &read_set, &write_set, &error_set, NULL) == 2);
    CHECK(!FD_ISSET(STDIN_FILENO, &read_set) && FD_ISSET(file, &read_set));
    CHECK(FD_ISSET(STDOUT_FILENO, &write_set) && !FD_ISSET(file, &error_set));

    int invalid = invalid_fd();
    struct timeval zero = {0};
    FD_ZERO(&read_set);
    FD_SET(invalid, &read_set);
    CHECK(select(invalid + 1, &read_set, NULL, NULL, &zero) == -1 && errno == EBADF);
}

static void test_timeout(void) {
    struct timespec start, end;
    CHECK(stdin_events(0) == 0);
    clock_gettime(CLOCK_MONOTONIC, &start);
    CHECK(stdin_events(50) == 0);
    clock_gettime(CLOCK_MONOTONIC, &end);
    CHECK((end.tv_sec - start.tv_sec) * 1000 + (end.tv_nsec - start.tv_nsec) / 1000000 >= 49);

    struct timeval timeout = {.tv_usec = 1000};
    fd_set read_set;
    FD_ZERO(&read_set);
    FD_SET(STDIN_FILENO, &read_set);
    CHECK(select(1, &read_set, NULL, NULL, &timeout) == 0 && !FD_ISSET(STDIN_FILENO, &read_set));
}

// Standard input is a pipe, and standard error is its other end.
static void test_stdin(int file) {
    CHECK(write(STDERR_FILENO, "x", 1) == 1);
    CHECK(stdin_events(-1) == POLLIN);

    // Files are always ready. They must not hide that there is input.
    struct pollfd fds[] = {{.fd = file, .events = POLLIN}, {.fd = STDIN_FILENO, .events = POLLIN}};
    CHECK(poll(fds, 2, -1) == 2 && fds[0].revents == POLLIN && fds[1].revents == POLLIN);
}

int main(int argc, char **argv) {
#ifdef USE_SOCKET
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    udp_socket = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(udp_socket >= 0 && bind(udp_socket, (struct sockaddr *)&address, sizeof(address)) == 0);
#endif
    if (argc > 1 && strcmp(argv[1], "wait") == 0) {
        CHECK(stdin_events(-1) & POLLIN);
    } else {
        int file = open("/files/file-with-a-long-name-0.txt", O_RDONLY);
        int directory = open("/files", O_RDONLY | O_DIRECTORY);
        CHECK(file >= 0 && directory >= 0);
        test_files(file, directory);
        test_select(file);
        test_timeout();
        test_stdin(file);
    }
    puts("ok");
    return 0;
}
