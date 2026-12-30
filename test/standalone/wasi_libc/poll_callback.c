#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <wasi/poll-waitables.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            printf("%s:%d: %s\n", __FILE__, __LINE__, #ok); \
            exit(1); \
        } \
    } while (0)

__attribute__((import_module("$root"), import_name("[waitable-set-new]")))
int32_t waitable_set_new(void);
__attribute__((import_module("$root"), import_name("[waitable-set-drop]")))
void waitable_set_drop(int32_t set);
__attribute__((import_module("[export]$root"), import_name("[task-return]wait")))
void task_return_wait(uint32_t byte);

enum { CALLBACK_EXIT = 0, CALLBACK_WAIT = 2 };

/// The program returns to the host while it waits, so nothing of this is on the stack.
static int32_t set;
static struct pollfd fds[2];
static struct __wasip3_poll *waiting;
static int sockets[2];

static struct sockaddr_in bind_loopback(int fd) {
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t len = sizeof(address);
    CHECK(bind(fd, (struct sockaddr *)&address, len) == 0);
    CHECK(getsockname(fd, (struct sockaddr *)&address, &len) == 0);
    return address;
}

static int32_t wait_for_input(void) {
    int ready;
    fds[0] = (struct pollfd){.fd = sockets[0], .events = POLLIN};
    fds[1] = (struct pollfd){.fd = sockets[1], .events = POLLIN};
    waiting = __wasip3_poll_start(fds, 2, set, &ready);
    CHECK(waiting != NULL && !ready);
    return CALLBACK_WAIT | set << 4;
}

__attribute__((export_name("[async-lift]wait")))
int32_t wait_export(void) {
    // `sockets[0]` waits for a connection, and `sockets[1]` for a datagram.
    sockets[0] = socket(AF_INET, SOCK_STREAM, 0);
    sockets[1] = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sockets[0] >= 0 && sockets[1] >= 0);
    struct sockaddr_in address = bind_loopback(sockets[0]);
    CHECK(listen(sockets[0], 1) == 0);

    set = waitable_set_new();
    int32_t code = wait_for_input();
    int client = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    CHECK(client >= 0);
    connect(client, (struct sockaddr *)&address, sizeof(address));
    return code;
}

__attribute__((export_name("[callback][async-lift]wait")))
int32_t wait_callback(int32_t event, int32_t waitable, uint32_t payload) {
    int handled = 0;
    int count = __wasip3_poll_finish(waiting, event, waitable, payload, &handled);
    CHECK(handled);
    if (count == 0) return wait_for_input();

    if (fds[0].revents) {
        CHECK(count == 1 && fds[0].revents == POLLIN && accept(sockets[0], NULL, NULL) >= 0);
        struct sockaddr_in address = bind_loopback(sockets[1]);
        int32_t code = wait_for_input();
        int sender = socket(AF_INET, SOCK_DGRAM, 0);
        CHECK(sendto(sender, "x", 1, 0, (struct sockaddr *)&address, sizeof(address)) == 1);
        return code;
    }

    char byte = 0;
    CHECK(fds[1].revents == POLLIN && recv(sockets[1], &byte, 1, 0) == 1 && byte == 'x');
    waitable_set_drop(set);
    task_return_wait(byte);
    return CALLBACK_EXIT;
}
