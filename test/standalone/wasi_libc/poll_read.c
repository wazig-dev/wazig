#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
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

static int stdin_events(int timeout) {
    struct pollfd fds[] = {{.fd = STDIN_FILENO, .events = POLLIN}, {.fd = udp_socket, .events = POLLIN}};
    int ready = poll(fds, 2, timeout);
    CHECK(ready == (fds[0].revents != 0) && fds[1].revents == 0);
    return fds[0].revents;
}

// `poll` must not take away any input. Standard input is a pipe, and standard error is its other end.
int main(void) {
#ifdef USE_SOCKET
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    udp_socket = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(udp_socket >= 0 && bind(udp_socket, (struct sockaddr *)&address, sizeof(address)) == 0);
#endif
    char buffer[8];
    CHECK(stdin_events(0) == 0);
    CHECK(write(STDERR_FILENO, "line\n", 5) == 5);
    CHECK(stdin_events(-1) == POLLIN);
    CHECK(read(STDIN_FILENO, buffer, 2) == 2 && memcmp(buffer, "li", 2) == 0);
    CHECK(stdin_events(-1) == POLLIN);
    CHECK(read(STDIN_FILENO, buffer, sizeof(buffer)) == 3 && memcmp(buffer, "ne\n", 3) == 0);

    // `read` waits for input, also after a `poll` that did not find any.
    CHECK(stdin_events(10) == 0);
    CHECK(write(STDERR_FILENO, "end", 3) == 3);
    CHECK(read(STDIN_FILENO, buffer, sizeof(buffer)) == 3 && memcmp(buffer, "end", 3) == 0);
    CHECK(stdin_events(0) == 0);

    // Standard input is never writable, and the others are never readable. That does not end the wait.
    struct pollfd wrong[] = {
        {.fd = STDIN_FILENO, .events = POLLIN | POLLOUT},
        {.fd = STDOUT_FILENO, .events = POLLIN},
        {.fd = STDERR_FILENO, .events = POLLIN},
    };
    CHECK(poll(wrong, 3, 10) == 0);
    CHECK(write(STDERR_FILENO, "x", 1) == 1);
    CHECK(poll(wrong, 3, -1) == 1 && wrong[0].revents == POLLIN);
    CHECK(read(STDIN_FILENO, buffer, sizeof(buffer)) == 1 && buffer[0] == 'x');
    puts("ok");
    return 0;
}
