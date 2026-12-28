#ifndef __wazig_sys_socket_h
#define __wazig_sys_socket_h

// Without this, the values of `SO_RCVTIMEO` and `SO_SNDTIMEO` depend on what was included before.
#include <bits/alltypes.h>

#include_next <sys/socket.h>

// wasi-libc does not have these.
#ifndef __wasip1__
#ifdef __cplusplus
extern "C" {
#endif

ssize_t sendmsg(int, const struct msghdr *, int);
ssize_t recvmsg(int, struct msghdr *, int);

#ifdef __cplusplus
}
#endif
#endif

#endif
