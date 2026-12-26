#ifndef __wasi_poll_waitables_h
#define __wasi_poll_waitables_h

// A wazig extension for WASI Preview 3.

#include <poll.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// A component model waitable: a subtask, or an end of a stream or future with an operation in
/// progress. It must not be in a waitable set.
struct __wazig_waitable {
    int32_t waitable;
    /// The code of the event that was delivered, or 0.
    int32_t event;
    /// The second word of the event, such as the subtask state or the stream copy result.
    uint32_t payload;
};

/// Like `poll`, but also waits for `waitables`. Returns the number of descriptors and waitables that
/// are ready, 0 after the timeout, or -1 with `errno`. An event is only delivered once. The caller
/// still has to drop subtasks that have returned. If there are waitables, a negative timeout waits for
/// `INT_MAX` milliseconds.
int __wazig_poll_waitables(struct pollfd *fds, nfds_t nfds, int timeout, struct __wazig_waitable *waitables,
                           size_t waitables_len);

#ifdef __cplusplus
}
#endif

#endif
