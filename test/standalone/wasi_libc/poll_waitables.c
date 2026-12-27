#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <wasi/poll-waitables.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            printf("%s:%d: %s\n", __FILE__, __LINE__, #ok); \
            exit(1); \
        } \
    } while (0)

__attribute__((import_module("wasi:clocks/monotonic-clock@0.3.0"), import_name("[async-lower]wait-for")))
uint32_t wait_for(uint64_t nanoseconds);
__attribute__((import_module("[subtask]"), import_name("drop")))
void subtask_drop(int32_t subtask);

enum { EVENT_SUBTASK = 1, SUBTASK_RETURNED = 2 };

static int64_t now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static struct __wasip3_waitable start_wait(int milliseconds) {
    uint32_t status = wait_for((uint64_t)milliseconds * 1000000);
    CHECK((status & 0xf) != SUBTASK_RETURNED);
    return (struct __wasip3_waitable){.waitable = (int32_t)(status >> 4)};
}

int main(void) {
    struct __wasip3_waitable items[2] = {start_wait(400), start_wait(100)};

    int64_t start = now();
    CHECK(__wasip3_poll_waitables(NULL, 0, 0, items, 2) == 0);
    CHECK(__wasip3_poll_waitables(NULL, 0, 20, items, 2) == 0);
    CHECK(now() - start < 90);

    // Without a timeout, the first waitable to finish ends the wait.
    CHECK(__wasip3_poll_waitables(NULL, 0, -1, items, 2) == 1);
    CHECK(items[0].event == 0);
    CHECK(items[1].event == EVENT_SUBTASK && (items[1].payload & 0xf) == SUBTASK_RETURNED);
    CHECK(now() - start >= 60 && now() - start < 350);
    subtask_drop(items[1].waitable);

    // Descriptors that are negative are ignored, so only the waitable ends the wait.
    struct pollfd ignored = {.fd = -1, .events = POLLIN};
    struct __wasip3_waitable wait = start_wait(50);
    CHECK(__wasip3_poll_waitables(&ignored, 1, -1, &wait, 1) == 1 && wait.event == EVENT_SUBTASK);
    subtask_drop(wait.waitable);

    // This returns for the descriptor before it waits. A later poll must not use the waitables.
    struct pollfd invalid = {.fd = 999, .events = 0};
    struct pollfd fd = {.fd = 1, .events = POLLOUT};
    wait = start_wait(50);
    CHECK(__wasip3_poll_waitables(&invalid, 1, -1, &wait, 1) == 1 && invalid.revents == POLLNVAL);
    nanosleep(&(struct timespec){.tv_nsec = 100000000}, NULL);
    CHECK(poll(&fd, 1, 0) == 1 && wait.event == 0);
    CHECK(__wasip3_poll_waitables(NULL, 0, 0, &wait, 1) == 1 && wait.event == EVENT_SUBTASK);
    subtask_drop(wait.waitable);

    // An event that is already there is returned with a descriptor that is always ready.
    nanosleep(&(struct timespec){.tv_nsec = 450000000}, NULL);
    CHECK(__wasip3_poll_waitables(&fd, 1, -1, items, 1) == 2);
    CHECK(fd.revents == POLLOUT && items[0].event == EVENT_SUBTASK);
    subtask_drop(items[0].waitable);

    CHECK(__wasip3_poll_waitables(&fd, 1, 0, NULL, 0) == 1);
    puts("ok");
    return 0;
}
