#ifndef __wazig_header_fcntl_h
#define __wazig_header_fcntl_h

#include_next <__header_fcntl.h>

// `fcntl` does not support these, and programs use them if they are defined.
#undef F_DUPFD
#undef F_DUPFD_CLOEXEC

#endif