#ifndef __wasi_poll_waitables_h
#define __wasi_poll_waitables_h

// A WASI Preview 3 extension.

#include <poll.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// A component model waitable: a subtask, or an end of a stream or future with an operation in
/// progress. It must not be in a waitable set.
struct __wasip3_waitable {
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
int __wasip3_poll_waitables(struct pollfd *fds, nfds_t nfds, int timeout, struct __wasip3_waitable *waitables,
                            size_t waitables_len);

/// A wait for descriptors that does not block, so that an async export with a callback can return to the
/// host while it waits, and the host can start other calls in the instance.
struct __wasip3_poll;

/// Starts to wait for `fds` as `poll` does, and adds what has to be waited for to `waitable_set`. Sets
/// `*ready` to 1 if a descriptor is ready already, then there is nothing to wait for, or else to 0. Returns
/// NULL with `errno` if this fails.
///
/// `fds` and `waitable_set` have to stay valid until `__wasip3_poll_finish`, which has to be called exactly
/// once. That can be in another task than this call, and also after this task has returned.
struct __wasip3_poll *__wasip3_poll_start(struct pollfd *fds, nfds_t nfds, int32_t waitable_set, int *ready);

/// Ends the wait, sets `revents`, frees `poll`, and returns the number of descriptors that are ready. To go
/// on waiting, start again.
///
/// Every event of `waitable_set` has to be passed to this function before something else uses the
/// descriptors. `event`, `waitable` and `payload` are the arguments of the callback, or the results of
/// `waitable-set.wait`. `event` is 0 to end the wait without an event. `*handled` is set to 1 if the event
/// belonged to this wait, or to 0 if it is for the caller. `handled` can be NULL.
///
/// This can return 0 although the event belonged to the wait: any other use of a descriptor in the same
/// direction, such as `recv`, `accept`, `poll` or `close`, ends the wait early and gives it an event. If
/// several waits are for the same descriptor, all of them get an event when the first one ends. Input that
/// was received while waiting is never lost: the next `recv` or `read` returns it.
int __wasip3_poll_finish(struct __wasip3_poll *poll, int32_t event, int32_t waitable, uint32_t payload,
                         int *handled);

#ifdef __cplusplus
}
#endif

#endif
