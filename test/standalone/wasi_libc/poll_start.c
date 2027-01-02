#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include <wasi/libc.h>
#include <wasi/poll-waitables.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            printf("%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            exit(1); \
        } \
    } while (0)

__attribute__((import_module("$root"), import_name("[waitable-set-new]")))
int32_t waitable_set_new(void);
__attribute__((import_module("$root"), import_name("[waitable-set-drop]")))
void waitable_set_drop(int32_t set);
__attribute__((import_module("$root"), import_name("[waitable-set-wait]")))
int32_t waitable_set_wait(int32_t set, int32_t *payload);
__attribute__((import_module("$root"), import_name("[waitable-set-poll]")))
int32_t waitable_set_poll(int32_t set, int32_t *payload);
__attribute__((import_module("$root"), import_name("[waitable-join]")))
void waitable_join(int32_t waitable, int32_t set);
__attribute__((import_module("[subtask]"), import_name("drop")))
void subtask_drop(int32_t subtask);
__attribute__((import_module("wasi:clocks/monotonic-clock@0.3.0"), import_name("[async-lower]wait-for")))
uint32_t wait_for(uint64_t nanoseconds);

enum { EVENT_TASK_CANCELLED = 6 };

struct wait {
    struct pollfd fds[2];
    nfds_t nfds;
    int32_t set;
    int ready;
    struct __wasip3_poll *poll;
};

static void start(struct wait *w) {
    w->ready = -1;
    w->poll = __wasip3_poll_start(w->fds, w->nfds, w->set, &w->ready);
    CHECK(w->poll != NULL);
}

static struct wait start_one(int fd, short events) {
    struct wait w = {.fds = {{.fd = fd, .events = events}}, .nfds = 1, .set = waitable_set_new()};
    return w;
}

/// Starts a wait for something that is not ready.
#define START(name, fd, events) \
    struct wait name = start_one(fd, events); \
    start(&name); \
    CHECK(name.ready == 0)

static int finish_with(struct wait *w, int32_t event, int32_t *payload, int is_own) {
    int handled = -1;
    int count = __wasip3_poll_finish(w->poll, event, payload[0], payload[1], &handled);
    CHECK(handled == is_own);
    return count;
}

/// Waits for an event of the descriptors.
static int finish(struct wait *w) {
    int32_t payload[2];
    int32_t event = waitable_set_wait(w->set, payload);
    return finish_with(w, event, payload, 1);
}

static int finish_now(struct wait *w) {
    return __wasip3_poll_finish(w->poll, 0, 0, 0, NULL);
}

static int has_event(struct wait *w) {
    int32_t payload[2];
    // This takes the event, so it is only for waits that must not have one.
    return waitable_set_poll(w->set, payload) != 0;
}

static void end(struct wait *w) {
    // This traps if something is still in the set.
    waitable_set_drop(w->set);
}

static void sleep_ms(int milliseconds) {
    nanosleep(&(struct timespec){.tv_nsec = milliseconds * 1000000L}, NULL);
}

static struct sockaddr_in address_of(int fd) {
    struct sockaddr_in address;
    socklen_t len = sizeof(address);
    CHECK(getsockname(fd, (struct sockaddr *)&address, &len) == 0);
    return address;
}

static int listener;

struct pair {
    int client, server;
};

static struct pair connect_pair(void) {
    struct sockaddr_in address = address_of(listener);
    struct pair pair;
    pair.client = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    CHECK(pair.client >= 0);

    struct wait accepting = start_one(listener, POLLIN);
    start(&accepting);
    CHECK(accepting.ready == 0);
    int connected = connect(pair.client, (struct sockaddr *)&address, sizeof(address)) == 0;
    CHECK(connected || errno == EINPROGRESS);
    if (!connected) {
        // Something else that finds out about the connection ends a wait for it.
        struct wait connecting = start_one(pair.client, POLLOUT);
        start(&connecting);
        CHECK(getpeername(pair.client, (struct sockaddr *)&address, &(socklen_t){sizeof(address)}) == 0 || errno == ENOTCONN);
        CHECK((connecting.ready ? finish_now(&connecting) : finish(&connecting)) == connecting.ready);

        // Both directions wait for the connection, but it does not mean that there is input.
        connecting.fds[0].events = POLLIN | POLLOUT;
        start(&connecting);
        if (!connecting.ready) {
            struct wait other = start_one(pair.client, POLLOUT);
            start(&other);
            CHECK(!other.ready && finish(&connecting) == 1);
            CHECK(finish(&other) == 0);
            end(&other);
        } else {
            CHECK(finish_now(&connecting) == 1);
        }
        CHECK(connecting.fds[0].revents == POLLOUT);
        end(&connecting);
    }
    int error;
    socklen_t len = sizeof(error);
    CHECK(getsockopt(pair.client, SOL_SOCKET, SO_ERROR, &error, &len) == 0 && error == 0);

    CHECK(finish(&accepting) == 1 && accepting.fds[0].revents == POLLIN);
    end(&accepting);
    pair.server = accept(listener, NULL, NULL);
    CHECK(pair.server >= 0);
    return pair;
}

static void close_pair(struct pair pair) {
    CHECK(close(pair.client) == 0 && close(pair.server) == 0);
}

static int has_input(int fd, const char *expected) {
    char buffer[16];
    size_t len = strlen(expected);
    return recv(fd, buffer, sizeof(buffer), 0) == (ssize_t)len && memcmp(buffer, expected, len) == 0;
}

/// Two waits at the same time only end for their own descriptors.
static void test_two_waits(void) {
    struct pair a = connect_pair(), b = connect_pair();
    START(wait_a, a.server, POLLIN);
    START(wait_b, b.server, POLLIN);

    CHECK(send(b.client, "b", 1, 0) == 1);
    CHECK(finish(&wait_b) == 1 && wait_b.fds[0].revents == POLLIN);
    CHECK(!has_event(&wait_a));
    CHECK(has_input(b.server, "b"));

    // The other direction does not end the wait.
    CHECK(send(a.server, "out", 3, 0) == 3);
    struct pollfd client = {.fd = a.client, .events = POLLIN};
    CHECK(poll(&client, 1, -1) == 1 && has_input(a.client, "out"));
    CHECK(!has_event(&wait_a));

    CHECK(send(a.client, "a", 1, 0) == 1);
    CHECK(finish(&wait_a) == 1 && wait_a.fds[0].revents == POLLIN);

    // It was not read yet, so there is nothing to wait for.
    start(&wait_a);
    CHECK(wait_a.ready == 1 && finish_now(&wait_a) == 1 && wait_a.fds[0].revents == POLLIN);
    CHECK(has_input(a.server, "a"));

    // One wait for both, where the second descriptor is ready.
    struct wait both = {
        .fds = {{.fd = a.server, .events = POLLIN}, {.fd = b.server, .events = POLLIN}},
        .nfds = 2,
        .set = waitable_set_new(),
    };
    start(&both);
    CHECK(!both.ready && send(b.client, "2", 1, 0) == 1);
    CHECK(finish(&both) == 1 && both.fds[0].revents == 0 && both.fds[1].revents == POLLIN);
    CHECK(has_input(b.server, "2"));
    end(&both);

    // The end of the input is an event too.
    start(&wait_a);
    CHECK(!wait_a.ready && close(a.client) == 0);
    CHECK(finish(&wait_a) == 1 && (wait_a.fds[0].revents & POLLIN));
    CHECK(has_input(a.server, ""));
    CHECK(close(a.server) == 0);
    close_pair(b);
    end(&wait_a);
    end(&wait_b);
}

/// Input that arrives while a wait ends stays in the socket.
static void test_finish_without_event(void) {
    struct pair pair = connect_pair();
    START(wait, pair.server, POLLIN);
    CHECK(finish_now(&wait) == 0 && wait.fds[0].revents == 0);

    start(&wait);
    CHECK(!wait.ready && send(pair.client, "kept", 4, 0) == 4);
    sleep_ms(50);
    if (finish_now(&wait) == 0) {
        // The host was slow.
        start(&wait);
        CHECK((wait.ready ? finish_now(&wait) : finish(&wait)) == 1);
    }
    CHECK(wait.fds[0].revents == POLLIN && has_input(pair.server, "kept"));

    // Events of other waitables in the set are for the caller. They end the wait too.
    start(&wait);
    // On a busy computer, a short wait can end before the call returns. Then there is no subtask to wait for.
    uint32_t status;
    for (uint64_t ns = 1000000; ((status = wait_for(ns)) & 15) != 1;) ns *= 2;
    int32_t timer = (int32_t)(status >> 4), payload[2];
    waitable_join(timer, wait.set);
    int32_t event = waitable_set_wait(wait.set, payload);
    CHECK(payload[0] == timer);
    CHECK(finish_with(&wait, event, payload, 0) == 0);
    waitable_join(timer, 0);
    subtask_drop(timer);

    // The arguments of the callback when the host cancels the call.
    start(&wait);
    CHECK(!wait.ready && finish_with(&wait, EVENT_TASK_CANCELLED, (int32_t[2]){0, 0}, 0) == 0);

    close_pair(pair);
    end(&wait);
}

/// Everything else that uses the descriptor ends the wait, and the task that waits gets an event.
static void test_other_uses(void) {
    struct pair pair = connect_pair();
    START(wait, pair.server, POLLIN);
    CHECK(send(pair.client, "recv", 4, 0) == 4);
    CHECK(has_input(pair.server, "recv"));
    CHECK(finish(&wait) == 0 && wait.fds[0].revents == 0);

    start(&wait);
    char byte;
    CHECK(!wait.ready && recv(pair.server, &byte, 1, MSG_DONTWAIT) < 0 && errno == EAGAIN);
    CHECK(finish(&wait) == 0);

    start(&wait);
    struct pollfd fd = {.fd = pair.server, .events = POLLIN};
    CHECK(!wait.ready && poll(&fd, 1, 0) == 0);
    CHECK(finish(&wait) == 0);

    start(&wait);
    CHECK(!wait.ready && send(pair.client, "poll", 4, 0) == 4 && poll(&fd, 1, -1) == 1);
    CHECK(finish(&wait) == 0);
    start(&wait);
    CHECK(wait.ready && finish_now(&wait) == 1);
    CHECK(has_input(pair.server, "poll"));

    // Without an event, too.
    start(&wait);
    CHECK(!wait.ready && poll(&fd, 1, 0) == 0);
    CHECK(finish_now(&wait) == 0);

    // The second wait gets an event when the first one ends, however it ends.
    START(other, pair.server, POLLIN);
    start(&wait);
    CHECK(!wait.ready && finish_now(&other) == 0);
    CHECK(finish(&wait) == 0);
    start(&wait);
    start(&other);
    CHECK(!wait.ready && !other.ready && send(pair.client, "both", 4, 0) == 4);
    CHECK(finish(&wait) == 1 && finish(&other) == 0);
    start(&other);
    CHECK(other.ready && finish_now(&other) == 1);
    CHECK(has_input(pair.server, "both"));
    // This time, the second one ends first.
    start(&wait);
    start(&other);
    CHECK(finish_now(&other) == 0 && !has_event(&wait) && finish_now(&wait) == 0);
    end(&other);

    start(&wait);
    CHECK(!wait.ready && shutdown(pair.server, SHUT_RD) == 0);
    CHECK(finish(&wait) == 0);
    start(&wait);
    CHECK(wait.ready && finish_now(&wait) == 1 && (wait.fds[0].revents & POLLIN));
    close_pair(pair);

    pair = connect_pair();
    wait.fds[0].fd = pair.server;
    start(&wait);
    CHECK(!wait.ready && close(pair.server) == 0);
    CHECK(finish(&wait) == 0);
    start(&wait);
    CHECK(wait.ready && finish_now(&wait) == 1 && wait.fds[0].revents == POLLNVAL);
    CHECK(close(pair.client) == 0);
    end(&wait);

    // A wait for a connection, while something else accepts it.
    START(accepting, listener, POLLIN);
    pair.client = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = address_of(listener);
    CHECK(connect(pair.client, (struct sockaddr *)&address, sizeof(address)) == 0);
    pair.server = accept(listener, NULL, NULL);
    CHECK(pair.server >= 0 && finish(&accepting) == 0);
    close_pair(pair);
    end(&accepting);

    // A listening socket is never writable, but it can be closed.
    int fd2 = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(fd2 >= 0 && listen(fd2, 1) == 0);
    START(writing, fd2, POLLOUT);
    CHECK(close(fd2) == 0 && finish(&writing) == 0);
    end(&writing);
}

/// A socket that has no space is a wait for output.
static void test_output(void) {
    static char data[1 << 20];
    struct pair pair = connect_pair();
    long long sent = 0, received = 0;
    for (;;) {
        ssize_t count = send(pair.client, data, sizeof(data), 0);
        if (count < 0) break;
        sent += count;
    }
    CHECK(errno == EAGAIN);
    struct wait wait = start_one(pair.client, POLLOUT);
    // The host can still have taken the data by now, then the socket is ready.
    for (int i = 0; i < 100; i++) {
        start(&wait);
        if (!wait.ready) break;
        CHECK(finish_now(&wait) == 1);
        ssize_t count = send(pair.client, data, sizeof(data), 0);
        if (count > 0) sent += count;
    }
    CHECK(!wait.ready);
    ssize_t count = send(pair.client, data, 1, 0);
    CHECK(count == 1 || errno == EAGAIN);
    if (count > 0) sent += count;
    CHECK(finish(&wait) == 0);
    start(&wait);
    while (received < sent) {
        count = recv(pair.server, data, sizeof(data), 0);
        CHECK(count > 0);
        received += count;
    }
    CHECK(received == sent);
    CHECK((wait.ready ? finish_now(&wait) : finish(&wait)) == 1 && wait.fds[0].revents == POLLOUT);
    close_pair(pair);
    end(&wait);
}

static void test_udp(void) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0), other = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    // There is nothing to wait for until the socket has an address.
    START(wait, fd, POLLIN);
    CHECK(fd >= 0 && other >= 0 && bind(fd, (struct sockaddr *)&address, sizeof(address)) == 0);
    CHECK(finish(&wait) == 0);
    address = address_of(fd);

    start(&wait);
    CHECK(!wait.ready);
    CHECK(sendto(other, "udp", 3, 0, (struct sockaddr *)&address, sizeof(address)) == 3);
    CHECK(finish(&wait) == 1 && wait.fds[0].revents == POLLIN);
    CHECK(has_input(fd, "udp"));

    start(&wait);
    CHECK(!wait.ready && sendto(other, "1", 1, 0, (struct sockaddr *)&address, sizeof(address)) == 1);
    CHECK(has_input(fd, "1"));
    CHECK(finish(&wait) == 0);

    start(&wait);
    CHECK(!wait.ready && close(fd) == 0 && finish(&wait) == 0);
    CHECK(close(other) == 0);
    end(&wait);
}

/// Standard error is the other end of standard input, see `build.zig`.
static void test_stdin(void) {
    char buffer[16];
    START(wait, 0, POLLIN);
    CHECK(finish_now(&wait) == 0);
    start(&wait);
    START(other, 0, POLLIN);
    CHECK(!wait.ready && write(2, "in", 2) == 2);
    CHECK(finish(&wait) == 1 && wait.fds[0].revents == POLLIN);
    CHECK(finish(&other) == 0);
    CHECK(read(0, buffer, sizeof(buffer)) == 2 && memcmp(buffer, "in", 2) == 0);

    start(&wait);
    CHECK(!wait.ready && write(2, "2", 1) == 1);
    CHECK(read(0, buffer, sizeof(buffer)) == 1 && buffer[0] == '2');
    CHECK(finish(&wait) == 0);
    end(&wait);
    end(&other);
}

/// The host reuses the numbers of dropped handles, the last one first. After many new handles there are no gaps,
/// so the last number shows how many handles there are.
static int count_handles(void) {
    int32_t sets[100];
    for (int i = 0; i < 100; i++) sets[i] = waitable_set_new();
    for (int i = 99; i >= 0; i--) waitable_set_drop(sets[i]);
    return sets[99] - 100;
}

/// Something that replaces standard input ends the wait for it.
static void test_replaced_stdin(void) {
    struct pair pair = connect_pair();
    START(wait, 0, POLLIN);
    int handles = count_handles();
    CHECK(__wasilibc_fd_renumber(pair.server, 0) == 0);
    CHECK(finish(&wait) == 0);
    // The stream and the future of standard input.
    CHECK(count_handles() == handles - 2);
    start(&wait);
    CHECK(!wait.ready && write(2, "in", 2) == 2 && send(pair.client, "socket", 6, 0) == 6);
    CHECK(finish(&wait) == 1 && wait.fds[0].revents == POLLIN);
    CHECK(has_input(0, "socket"));
    CHECK(close(0) == 0 && close(pair.client) == 0);
    start(&wait);
    CHECK(wait.ready && finish_now(&wait) == 1 && wait.fds[0].revents == POLLNVAL);
    end(&wait);
}

static void test_no_wait(void) {
    int32_t set = waitable_set_new();
    int ready = -1;
    struct __wasip3_poll *poll = __wasip3_poll_start(NULL, 0, set, &ready);
    CHECK(poll != NULL && ready == 0);
    CHECK(__wasip3_poll_finish(poll, 0, 0, 0, NULL) == 0);

    // A descriptor that is ready ends the wait for the others.
    struct pollfd fds[100];
    for (int i = 0; i < 100; i++) fds[i] = (struct pollfd){.fd = i == 50 ? 1 : listener, .events = POLLIN | POLLOUT};
    poll = __wasip3_poll_start(fds, 100, set, &ready);
    CHECK(poll != NULL && ready == 1);
    CHECK(__wasip3_poll_finish(poll, 0, 0, 0, NULL) == 1 && fds[50].revents == POLLOUT && fds[49].revents == 0);

    fds[0] = (struct pollfd){.fd = 999, .events = 0};
    fds[1] = (struct pollfd){.fd = -1, .events = POLLIN};
    fds[2] = (struct pollfd){.fd = 0, .events = POLLIN};
    poll = __wasip3_poll_start(fds, 3, set, &ready);
    CHECK(poll != NULL && ready == 1);
    CHECK(__wasip3_poll_finish(poll, 0, 0, 0, NULL) == 1 && fds[0].revents == POLLNVAL && fds[2].revents == 0);

    fds[0] = (struct pollfd){.fd = 0, .events = POLLPRI};
    errno = 0;
    CHECK(__wasip3_poll_start(fds, 1, set, &ready) == NULL && errno == ENOSYS);
    waitable_set_drop(set);
}

int main(void) {
    listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    CHECK(listener >= 0 && bind(listener, (struct sockaddr *)&address, sizeof(address)) == 0);
    CHECK(listen(listener, 8) == 0);

    test_two_waits();
    test_finish_without_event();
    test_other_uses();
    test_output();
    test_udp();
    test_stdin();
    test_no_wait();
    test_replaced_stdin();
    puts("ok");
    return 0;
}
