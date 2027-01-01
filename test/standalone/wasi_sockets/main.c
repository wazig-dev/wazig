#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>
#include <wasi/api.h>
#include <wasi/libc.h>

static void fail(const char *what) {
    fprintf(stderr, "%s: errno=%d (%s)\n", what, errno, strerror(errno));
    exit(1);
}

static void check(int ok, const char *what) {
    if (!ok) fail(what);
}

// Waits without `usleep`, which returns at once on Preview 2.
static void wait_ms(int ms) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct pollfd nothing = {.fd = fd, .events = 0};
    check(fd >= 0 && poll(&nothing, 1, ms) == 0, "wait");
    close(fd);
}

static int poll_one(int fd, short events, int timeout) {
    struct pollfd pollfd = {.fd = fd, .events = events};
    check(poll(&pollfd, 1, timeout) >= 0, "poll");
    return pollfd.revents;
}

static int socket_error(int fd) {
    int error = -1;
    socklen_t length = sizeof(error);
    check(getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, "SO_ERROR");
    return error;
}

static void check_file_poll_results(const struct pollfd *fds) {
    check((fds[1].revents & POLLOUT) != 0, "stdout writable");
    check((fds[2].revents & POLLIN) != 0, "regular file readable");
    check((fds[4].revents & POLLNVAL) != 0, "closed descriptor invalid");
}

static void test_mixed_poll(void) {
    int regular = open("/files/regular.txt", O_RDONLY);
    int directory = open("/files", O_RDONLY | O_DIRECTORY);
    int closed = open("/files/regular.txt", O_RDONLY);
    check(regular >= 0 && directory >= 0 && closed >= 0, "open poll files");
    check(close(closed) == 0, "close poll descriptor");

    struct pollfd before[5] = {
        {.fd = STDIN_FILENO, .events = POLLIN},
        {.fd = STDOUT_FILENO, .events = POLLOUT},
        {.fd = regular, .events = POLLIN},
        {.fd = directory, .events = POLLIN},
        {.fd = closed, .events = POLLIN},
    };
    check(poll(before, 5, 0) >= 4, "poll files before socket");
    check_file_poll_results(before);

    int socket_fd = socket(AF_INET, SOCK_DGRAM, 0);
    check(socket_fd >= 0, "socket for mixed poll");
    struct pollfd mixed[6];
    memcpy(mixed, before, sizeof(before));
    for (size_t i = 0; i < 5; ++i) mixed[i].revents = 0;
    mixed[5] = (struct pollfd){.fd = socket_fd, .events = POLLOUT};
    check(poll(mixed, 6, 0) >= 4, "poll mixed descriptors");
    check_file_poll_results(mixed);
    check((mixed[5].revents & POLLOUT) != 0, "socket writable in mixed poll");

    for (size_t i = 0; i < 5; ++i) mixed[i].revents = 0;
    check(poll(mixed, 5, 0) >= 4, "poll only files after socket");
    check_file_poll_results(mixed);

    fd_set read_set;
    fd_set write_set;
    FD_ZERO(&read_set);
    FD_ZERO(&write_set);
    FD_SET(regular, &read_set);
    FD_SET(STDOUT_FILENO, &write_set);
    struct timeval zero = {0};
    check(select(regular + 1, &read_set, &write_set, NULL, &zero) == 2, "select files after socket");

    FD_ZERO(&read_set);
    FD_SET(closed, &read_set);
    errno = 0;
    check(select(closed + 1, &read_set, NULL, NULL, &zero) == -1 && errno == EBADF,
          "select closed descriptor");

    check(close(socket_fd) == 0, "close mixed poll socket");
    check(close(directory) == 0 && close(regular) == 0, "close poll files");
}

static void test_delayed_stdin(void) {
    int socket_fd = socket(AF_INET, SOCK_DGRAM, 0);
    check(socket_fd >= 0, "socket for delayed stdin");
    struct pollfd fds[2] = {
        {.fd = STDIN_FILENO, .events = POLLIN},
        {.fd = socket_fd, .events = 0},
    };
    check(poll(fds, 2, 1000) == 1, "poll delayed stdin");
    check((fds[0].revents & POLLIN) != 0 && fds[1].revents == 0, "delayed stdin result");
    check(close(socket_fd) == 0, "close delayed stdin socket");
}

static void test_delayed_stdin_zero(int with_socket) {
    int socket_fd = socket(AF_INET, SOCK_DGRAM, 0);
    check(socket_fd >= 0, "socket for zero-timeout stdin");
    struct pollfd fds[2] = {
        {.fd = STDIN_FILENO, .events = POLLIN},
        {.fd = socket_fd, .events = 0},
    };
    int ready = 0;
    for (int attempt = 0; attempt < 1000 && !ready; ++attempt) {
        ready = poll(fds, with_socket ? 2 : 1, 0);
        check(ready >= 0, "poll zero-timeout stdin");
        if (!ready) wait_ms(1);
    }
    check(ready == 1 && (fds[0].revents & POLLIN) != 0, "delayed zero-timeout stdin result");
    check(close(socket_fd) == 0, "close zero-timeout stdin socket");
}

static int make_listener(struct sockaddr_in *address) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    check(fd >= 0, "socket listener");
    int yes = 1;
    check(setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) == 0, "setsockopt reuseaddr");
    memset(address, 0, sizeof(*address));
    address->sin_family = AF_INET;
    address->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    check(bind(fd, (struct sockaddr *)address, sizeof(*address)) == 0, "bind listener");
    socklen_t address_len = sizeof(*address);
    check(getsockname(fd, (struct sockaddr *)address, &address_len) == 0, "getsockname listener");
    check(address->sin_port != 0, "ephemeral port");
    check(listen(fd, 16) == 0, "listen");
    return fd;
}

static void test_socket_descriptor_apis(int peer, int client) {
#ifdef __wasip2__
    char byte;
    errno = 0;
    check(isatty(peer) == 0 && errno == ENOTTY, "isatty socket");
    errno = 0;
    check(lseek(peer, 0, SEEK_CUR) == -1 && errno == ESPIPE, "lseek socket");
    errno = 0;
    check(fsync(peer) == -1 && errno == EINVAL, "fsync socket");
    errno = 0;
    check(ftruncate(peer, 0) == -1 && errno == EINVAL, "ftruncate socket");
    errno = 0;
    check(pread(peer, &byte, 1, 0) == -1 && errno == ESPIPE, "pread socket");
    errno = 0;
    check(faccessat(peer, "child", F_OK, 0) == -1 && errno == ENOTDIR, "faccessat socket");

#else
    (void)peer;
    (void)client;
#endif
}

static void test_tcp(void) {
    struct sockaddr_in address;
    int listener = make_listener(&address);
    int client = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, IPPROTO_TCP);
    check(client >= 0, "socket client");

    errno = 0;
    int connect_result = connect(client, (struct sockaddr *)&address, sizeof(address));
    check(connect_result == 0 || (connect_result < 0 && errno == EINPROGRESS), "nonblocking connect");

    struct pollfd fds[2] = {
        {.fd = listener, .events = POLLIN},
        {.fd = client, .events = POLLOUT},
    };
    int listener_ready = 0;
    int client_ready = connect_result == 0;
    for (int attempt = 0; attempt < 50 && (!listener_ready || !client_ready); ++attempt) {
        fds[0].events = listener_ready ? 0 : POLLIN;
        fds[1].events = client_ready ? 0 : POLLOUT;
        check(poll(fds, 2, 100) >= 0, "poll connect");
        listener_ready |= (fds[0].revents & POLLIN) != 0;
        client_ready |= (fds[1].revents & POLLOUT) != 0;
    }
    check(listener_ready, "listener readable");
    check(client_ready, "client writable");

    check(socket_error(client) == 0, "connect completed");

    int peer = accept4(listener, NULL, NULL, SOCK_NONBLOCK);
    check(peer >= 0, "accept4");
    struct sockaddr_in peer_address;
    socklen_t peer_address_len = sizeof(peer_address);
    check(getpeername(peer, (struct sockaddr *)&peer_address, &peer_address_len) == 0, "getpeername");
    struct stat st;
    check(fstat(peer, &st) == 0 && S_ISSOCK(st.st_mode), "fstat socket");
    test_socket_descriptor_apis(peer, client);

    unsigned char tiny = 0;
    socklen_t tiny_len = sizeof(tiny);
    errno = 0;
    check(getsockopt(peer, SOL_SOCKET, SO_TYPE, &tiny, &tiny_len) == -1 && errno == EINVAL,
          "small getsockopt");
    check(tiny_len == sizeof(tiny) && tiny == 0, "small getsockopt unchanged");

    const char request[] = "hello over preview2";
    check(write(client, request, sizeof(request)) == sizeof(request), "write tcp");
    fds[0] = (struct pollfd){.fd = peer, .events = POLLIN};
    check(poll(fds, 1, 5000) == 1 && (fds[0].revents & POLLIN), "poll tcp data");
    char response[64] = {0};
    // Reading them twice shows that `MSG_PEEK` leaves the data there.
    for (int i = 0; i < 2; ++i) {
        memset(response, 0, sizeof(response));
        check(recv(peer, response, sizeof(response), MSG_PEEK) == sizeof(request), "peek tcp");
        check(memcmp(request, response, sizeof(request)) == 0, "peeked contents");
    }
    errno = 0;
    check(recv(peer, response, sizeof(response), 0x1000) == -1 && errno == EOPNOTSUPP, "unsupported recv flag");
    memset(response, 0, sizeof(response));
    check(read(peer, response, sizeof(response)) == sizeof(request), "read tcp");
    check(memcmp(request, response, sizeof(request)) == 0, "tcp contents");

    const char first[] = "vector ";
    const char second[] = "write";
    struct iovec write_iov[2] = {
        {.iov_base = (void *)first, .iov_len = sizeof(first) - 1},
        {.iov_base = (void *)second, .iov_len = sizeof(second)},
    };
    check(writev(client, write_iov, 2) == (ssize_t)(sizeof(first) + sizeof(second) - 1), "writev tcp");
    char vector_out[sizeof(first) + sizeof(second) - 1];
    struct iovec read_iov[2] = {
        {.iov_base = vector_out, .iov_len = sizeof(first) - 1},
        {.iov_base = vector_out + sizeof(first) - 1, .iov_len = sizeof(second)},
    };
    check(poll_one(peer, POLLIN, 5000) == POLLIN, "poll vector data");
    ssize_t vector_read = readv(peer, read_iov, 2);
    check(vector_read > 0, "readv tcp");
    if ((size_t)vector_read < sizeof(vector_out)) {
        check(poll_one(peer, POLLIN, 5000) == POLLIN, "poll rest of vector data");
        check(read(peer, vector_out + vector_read, sizeof(vector_out) - (size_t)vector_read) ==
                  (ssize_t)(sizeof(vector_out) - (size_t)vector_read),
              "finish vector read");
    }
    check(memcmp(first, vector_out, sizeof(first) - 1) == 0 &&
              memcmp(second, vector_out + sizeof(first) - 1, sizeof(second)) == 0,
          "vector contents");

    const char peek_first[] = "abc";
    const char peek_second[] = "def";
    check(send(client, peek_first, sizeof(peek_first) - 1, 0) == sizeof(peek_first) - 1,
          "send first TCP peek data");
    char peek_buffer[6] = {0};
    check(poll_one(peer, POLLIN, 5000) == POLLIN, "poll first TCP peek data");
    check(recv(peer, peek_buffer, sizeof(peek_first) - 1, MSG_PEEK) == sizeof(peek_first) - 1,
          "first TCP MSG_PEEK");
    struct pollfd peek_ready = {.fd = peer, .events = POLLIN};
    check(poll(&peek_ready, 1, 0) == 1 && (peek_ready.revents & POLLIN), "poll TCP peek cache");
#ifdef __wasip2__
    check(send(client, peek_second, sizeof(peek_second) - 1, 0) == sizeof(peek_second) - 1,
          "send more TCP peek data");
    int peek_available = -1;
    for (int attempt = 0; attempt < 100 && peek_available != (int)sizeof(peek_buffer); ++attempt) {
        check(ioctl(peer, FIONREAD, &peek_available) == 0, "FIONREAD");
        wait_ms(10);
    }
    check(peek_available == (int)sizeof(peek_buffer), "FIONREAD after TCP peek");
    check(recv(peer, peek_buffer, sizeof(peek_buffer), MSG_PEEK) == sizeof(peek_buffer),
          "second TCP MSG_PEEK");
    check(memcmp(peek_buffer, "abcdef", sizeof(peek_buffer)) == 0, "combined TCP peek data");
    memset(peek_buffer, 0, sizeof(peek_buffer));
    check(recv(peer, peek_buffer, sizeof(peek_buffer), MSG_WAITALL) == sizeof(peek_buffer),
          "TCP MSG_WAITALL after peek");
    check(memcmp(peek_buffer, "abcdef", sizeof(peek_buffer)) == 0, "TCP peek preserved data");
#else
    check(recv(peer, peek_buffer, sizeof(peek_first) - 1, 0) == sizeof(peek_first) - 1,
          "recv after TCP peek");
    check(send(client, peek_second, sizeof(peek_second) - 1, 0) == sizeof(peek_second) - 1,
          "send second TCP peek data");
    peek_ready = (struct pollfd){.fd = peer, .events = POLLIN};
    check(poll(&peek_ready, 1, 5000) == 1 && (peek_ready.revents & POLLIN),
          "poll second TCP peek data");
    check(recv(peer, peek_buffer, sizeof(peek_second) - 1, 0) == sizeof(peek_second) - 1,
          "recv second TCP peek data");
#endif
    struct pollfd drained = {.fd = peer, .events = POLLIN};
    check(poll(&drained, 1, 20) == 0, "poll drained TCP socket");
    struct timespec poll_start;
    struct timespec poll_end;
    clock_gettime(CLOCK_MONOTONIC, &poll_start);
    drained.events = 0;
    check(poll(&drained, 1, 50) == 0, "poll events zero");
    clock_gettime(CLOCK_MONOTONIC, &poll_end);
    long long elapsed_ns = (poll_end.tv_sec - poll_start.tv_sec) * 1000000000LL +
                           (poll_end.tv_nsec - poll_start.tv_nsec);
    check(elapsed_ns >= 40000000LL, "poll events zero timeout");

    const char waitall_data[] = "wait-all";
    int waitall_blocking = 0;
    check(ioctl(peer, FIONBIO, &waitall_blocking) == 0, "blocking socket for WAITALL");
    check(send(client, waitall_data, sizeof(waitall_data), 0) == sizeof(waitall_data), "send WAITALL data");
    char waitall_buffer[sizeof(waitall_data)];
    check(recv(peer, waitall_buffer, sizeof(waitall_buffer), MSG_WAITALL) == sizeof(waitall_buffer),
          "TCP MSG_WAITALL");
    check(memcmp(waitall_data, waitall_buffer, sizeof(waitall_data)) == 0, "TCP WAITALL contents");
    waitall_blocking = 1;
    check(ioctl(peer, FIONBIO, &waitall_blocking) == 0, "restore nonblocking socket");

    enum { transfer_size = 128 * 1024 };
    unsigned char *sent_data = malloc(transfer_size);
    unsigned char *received_data = malloc(transfer_size);
    check(sent_data != NULL && received_data != NULL, "allocate transfer");
    for (size_t i = 0; i < transfer_size; ++i) sent_data[i] = (unsigned char)(i * 17u);
    size_t sent = 0;
    size_t received = 0;
    while (received < transfer_size) {
        struct pollfd transfer[2] = {
            {.fd = client, .events = sent < transfer_size ? POLLOUT : 0},
            {.fd = peer, .events = POLLIN},
        };
        check(poll(transfer, 2, 5000) > 0, "poll large transfer");
        if (sent < transfer_size && (transfer[0].revents & POLLOUT)) {
            ssize_t n = send(client, sent_data + sent, transfer_size - sent, 0);
            if (n > 0) sent += (size_t)n;
            else check(errno == EAGAIN || errno == EWOULDBLOCK, "send large transfer");
        }
        if (transfer[1].revents & POLLIN) {
            ssize_t n = recv(peer, received_data + received, transfer_size - received, 0);
            if (n > 0)
                received += (size_t)n;
            else
                check(errno == EAGAIN || errno == EWOULDBLOCK, "recv large transfer");
        }
    }
    check(sent == transfer_size && memcmp(sent_data, received_data, transfer_size) == 0, "large transfer");
    free(received_data);
    free(sent_data);

#ifdef __wasip2__
    int stdio_client = socket(AF_INET, SOCK_STREAM, 0);
    check(stdio_client >= 0, "stdio client");
    check(connect(stdio_client, (struct sockaddr *)&address, sizeof(address)) == 0, "stdio connect");
    int stdio_peer = accept(listener, NULL, NULL);
    check(stdio_peer >= 0, "stdio accept");
    FILE *stream = fdopen(stdio_peer, "r+");
    check(stream != NULL, "fdopen socket");
    check(fputs("stdio", stream) >= 0 && fflush(stream) == 0, "write FILE socket");
    struct pollfd ready = {.fd = stdio_client, .events = POLLIN};
    check(poll(&ready, 1, 5000) == 1, "poll FILE socket data");
    char stdio_received[5];
    check(recv(stdio_client, stdio_received, sizeof(stdio_received), MSG_WAITALL) ==
              sizeof(stdio_received),
          "read FILE socket data");
    check(memcmp(stdio_received, "stdio", sizeof(stdio_received)) == 0, "FILE socket contents");
    check(fclose(stream) == 0, "fclose socket");
    check(close(stdio_client) == 0, "close stdio client");
#endif

    int available = -1;
    check(ioctl(peer, FIONREAD, &available) == 0 && available == 0, "FIONREAD");
    int blocking = 0;
    check(ioctl(peer, FIONBIO, &blocking) == 0, "FIONBIO blocking");
    struct timeval timeout = {.tv_sec = 0, .tv_usec = 20000};
    check(setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0, "SO_RCVTIMEO");
    errno = 0;
    check(recv(peer, response, sizeof(response), 0) < 0 && (errno == EAGAIN || errno == EWOULDBLOCK),
          "receive timeout");
    blocking = 1;
    check(ioctl(peer, FIONBIO, &blocking) == 0, "FIONBIO nonblocking");
    check(shutdown(client, SHUT_WR) == 0, "shutdown");
    check(close(client) == 0, "close client");
    int half_closed = poll_one(peer, POLLIN, 5000);
    check((half_closed & POLLIN) && !(half_closed & POLLHUP), "poll peer half-close");
#ifdef __wasip2__
    check(poll_one(peer, POLLIN | POLLOUT, 5000) == (POLLIN | POLLOUT), "peer half-close readiness");
#endif
    check(read(peer, response, sizeof(response)) == 0, "tcp eof");
    check(close(peer) == 0, "close peer");
    check(close(listener) == 0, "close listener");
}

static void test_close_with_pending_data(void) {
    struct sockaddr_in address;
    int listener = make_listener(&address);
    int client = socket(AF_INET, SOCK_STREAM, 0);
    check(client >= 0, "pending client socket");
    check(connect(client, (struct sockaddr *)&address, sizeof(address)) == 0, "pending connect");
    int peer = accept(listener, NULL, NULL);
    check(peer >= 0, "pending accept");
    const char pending[] = "data left unread";
    check(send(client, pending, sizeof(pending), 0) == sizeof(pending), "send pending data");
    check(close(peer) == 0, "close socket with pending data");
    check(close(client) == 0 && close(listener) == 0, "close pending peers");
}

static void test_udp_family(int family) {
    int server = socket(family, SOCK_DGRAM, IPPROTO_UDP);
    int client = socket(family, SOCK_DGRAM | SOCK_NONBLOCK, 0);
    check(server >= 0 && client >= 0, "udp sockets");

    struct sockaddr_storage storage;
    memset(&storage, 0, sizeof(storage));
    socklen_t length;
    if (family == AF_INET) {
        struct sockaddr_in *address = (struct sockaddr_in *)&storage;
        address->sin_family = AF_INET;
        address->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        length = sizeof(*address);
    } else {
        struct sockaddr_in6 *address = (struct sockaddr_in6 *)&storage;
        address->sin6_family = AF_INET6;
        address->sin6_addr = in6addr_loopback;
        length = sizeof(*address);
    }
    check(bind(server, (struct sockaddr *)&storage, length) == 0, "bind udp");
    check(getsockname(server, (struct sockaddr *)&storage, &length) == 0, "getsockname udp");

    int one = 1;
    const int tcp_options[] = {SO_KEEPALIVE, TCP_NODELAY, TCP_KEEPIDLE, TCP_KEEPINTVL, TCP_KEEPCNT};
    const int tcp_levels[] = {SOL_SOCKET, SOL_TCP, SOL_TCP, SOL_TCP, SOL_TCP};
    for (size_t i = 0; i < sizeof(tcp_options) / sizeof(tcp_options[0]); ++i) {
        errno = 0;
        check(setsockopt(client, tcp_levels[i], tcp_options[i], &one, sizeof(one)) == -1 &&
                  errno == ENOPROTOOPT,
              "TCP option on UDP");
    }

    const char message[] = "udp";
    check(sendto(client, message, 0, 0, (struct sockaddr *)&storage, length) == 0, "send empty udp");
    struct pollfd pollfd = {.fd = server, .events = POLLIN};
    check(poll(&pollfd, 1, 5000) == 1 && (pollfd.revents & POLLIN), "poll empty udp");
    char buffer[16] = {0};
    check(recv(server, buffer, sizeof(buffer), 0) == 0, "recv empty udp");

    check(sendto(client, message, sizeof(message), 0, (struct sockaddr *)&storage, length) == sizeof(message),
          "sendto udp");
    pollfd = (struct pollfd){.fd = server, .events = POLLIN};
    check(poll(&pollfd, 1, 5000) == 1 && (pollfd.revents & POLLIN), "poll udp");
    struct sockaddr_storage source;
    socklen_t source_len = sizeof(source);
    check(recvfrom(server, buffer, sizeof(buffer), 0, (struct sockaddr *)&source, &source_len) == sizeof(message),
          "recvfrom udp");
    check(memcmp(message, buffer, sizeof(message)) == 0, "udp contents");

    const char peek_message[] = "peek datagram";
    check(sendto(client, peek_message, sizeof(peek_message), 0, (struct sockaddr *)&storage, length) ==
              sizeof(peek_message),
          "send UDP peek data");
    check(poll_one(server, POLLIN, 5000) == POLLIN, "poll UDP peek data");
    int available = -1;
    check(ioctl(server, FIONREAD, &available) == 0 && available == (int)sizeof(peek_message),
          "FIONREAD UDP");
    memset(buffer, 0, sizeof(buffer));
    check(recv(server, buffer, sizeof(buffer), MSG_PEEK) == sizeof(peek_message), "MSG_PEEK UDP");
    check(memcmp(buffer, peek_message, sizeof(peek_message)) == 0, "MSG_PEEK UDP contents");
    pollfd = (struct pollfd){.fd = server, .events = POLLIN};
    check(poll(&pollfd, 1, 0) == 1 && (pollfd.revents & POLLIN), "poll UDP peek cache");
    available = -1;
    check(ioctl(server, FIONREAD, &available) == 0 && available == (int)sizeof(peek_message),
          "FIONREAD after UDP peek");
    memset(buffer, 0, sizeof(buffer));
    check(recv(server, buffer, sizeof(buffer), 0) == sizeof(peek_message), "recv after UDP peek");
    check(memcmp(buffer, peek_message, sizeof(peek_message)) == 0, "UDP peek preserved datagram");

    const char trunc_message[] = "truncate me";
    check(sendto(client, trunc_message, sizeof(trunc_message), 0, (struct sockaddr *)&storage, length) ==
              sizeof(trunc_message),
          "send UDP truncate data");
    char tiny[2];
    check(recv(server, tiny, sizeof(tiny), MSG_TRUNC) == sizeof(trunc_message), "MSG_TRUNC UDP");
    errno = 0;
    check(recv(server, buffer, sizeof(buffer), MSG_DONTWAIT) == -1 &&
              (errno == EAGAIN || errno == EWOULDBLOCK),
          "MSG_DONTWAIT UDP");
    errno = 0;
    check(recv(server, buffer, sizeof(buffer), 0x40000000) == -1 && errno == EOPNOTSUPP,
          "unknown recv flag");

    char msg_a[] = "send";
    char msg_b[] = "msg";
    struct iovec send_iov[2] = {
        {.iov_base = msg_a, .iov_len = sizeof(msg_a) - 1},
        {.iov_base = msg_b, .iov_len = sizeof(msg_b)},
    };
    struct msghdr send_header = {
        .msg_name = &storage,
        .msg_namelen = length,
        .msg_iov = send_iov,
        .msg_iovlen = 2,
    };
    check(sendmsg(client, &send_header, 0) == (ssize_t)(sizeof(msg_a) + sizeof(msg_b) - 1), "sendmsg udp");
    char recv_a[sizeof(msg_a) - 1];
    char recv_b[sizeof(msg_b)];
    struct iovec recv_iov[2] = {
        {.iov_base = recv_a, .iov_len = sizeof(recv_a)},
        {.iov_base = recv_b, .iov_len = sizeof(recv_b)},
    };
    struct msghdr recv_header = {
        .msg_name = &source,
        .msg_namelen = sizeof(source),
        .msg_iov = recv_iov,
        .msg_iovlen = 2,
    };
    check(recvmsg(server, &recv_header, 0) == (ssize_t)(sizeof(recv_a) + sizeof(recv_b)), "recvmsg udp");
    check(memcmp(msg_a, recv_a, sizeof(recv_a)) == 0 && memcmp(msg_b, recv_b, sizeof(recv_b)) == 0,
          "message contents");

    check(connect(client, (struct sockaddr *)&storage, length) == 0, "connect udp");
    check(sendto(client, message, sizeof(message), 0, (struct sockaddr *)&storage, length) == sizeof(message),
          "sendto the connected address");
    check(recv(server, buffer, sizeof(buffer), 0) == sizeof(message), "recv sendto connected udp");
    struct sockaddr_storage other = storage;
    ((struct sockaddr_in *)&other)->sin_port ^= htons(1);  // At the same place for IPv6.
    errno = 0;
    check(sendto(client, message, sizeof(message), 0, (struct sockaddr *)&other, length) == -1 && errno == EISCONN,
          "sendto another address");
    check(send(client, message, sizeof(message), 0) == sizeof(message), "send connected udp");
    check(recv(server, buffer, sizeof(buffer), 0) == sizeof(message), "recv connected udp");
    struct sockaddr unspec = {.sa_family = AF_UNSPEC};
    check(connect(client, &unspec, sizeof(unspec)) == 0, "disconnect udp");
    struct sockaddr_storage peer;
    socklen_t peer_len = sizeof(peer);
    errno = 0;
    check(getpeername(client, (struct sockaddr *)&peer, &peer_len) == -1 && errno == ENOTCONN,
          "getpeername disconnected UDP");
    check(close(client) == 0 && close(server) == 0, "close udp");
}

static void test_dns(void) {
    struct addrinfo hints = {
        .ai_family = AF_UNSPEC,
        .ai_socktype = SOCK_STREAM,
    };
    struct addrinfo *addresses = NULL;
    int result = getaddrinfo("localhost", "http", &hints, &addresses);
    if (result != 0) {
        fprintf(stderr, "getaddrinfo: %s\n", gai_strerror(result));
        exit(1);
    }
    check(addresses != NULL, "localhost addresses");
    freeaddrinfo(addresses);

    char host[INET6_ADDRSTRLEN];
    char service[16];
    struct sockaddr_in loopback = {
        .sin_family = AF_INET,
        .sin_port = htons(80),
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    check(getnameinfo((struct sockaddr *)&loopback, sizeof(loopback), host, sizeof(host), service, sizeof(service),
                      NI_NUMERICHOST | NI_NUMERICSERV) == 0,
          "getnameinfo");
    check(strcmp(host, "127.0.0.1") == 0 && strcmp(service, "80") == 0, "numeric name");

    addresses = NULL;
    result = getaddrinfo("", "80", &hints, &addresses);
    check(result != 0 && addresses == NULL, "empty DNS name");
}

static void test_file_socket_descriptor_ranges(void) {
#ifdef __wasip2__
    static int files[600];
    int first_socket = socket(AF_INET, SOCK_DGRAM, 0);
    size_t count = 0;
    while (count < sizeof(files) / sizeof(files[0])) {
        int fd = open("/files/regular.txt", O_RDONLY);
        if (fd < 0) break;
        files[count++] = fd;
    }
    check(count == sizeof(files) / sizeof(files[0]), "adapter descriptor capacity");
    int socket_fd = socket(AF_INET, SOCK_DGRAM, 0);
    check(socket_fd >= 0 && socket_fd < FD_SETSIZE, "socket descriptor range");
    check(first_socket >= 0 && first_socket != socket_fd, "different sockets");
    for (size_t i = 0; i < count; ++i) {
        check(files[i] != first_socket && files[i] != socket_fd, "different descriptors");
        struct stat info;
        check(fstat(files[i], &info) == 0 && S_ISREG(info.st_mode), "file descriptor");
        for (size_t j = 0; j < i; ++j) check(files[i] != files[j], "different files");
    }
    check(socket_error(first_socket) == 0 && socket_error(socket_fd) == 0, "socket descriptors");
    char first = 0;
    char last = 0;
    check(read(files[0], &first, 1) == 1 && first == 'r', "read first adapter descriptor");
    check(read(files[count - 1], &last, 1) == 1 && last == 'r', "read last adapter descriptor");
    check(close(socket_fd) == 0, "close high socket descriptor");
    check(close(first_socket) == 0, "close low socket descriptor");
    for (size_t i = 0; i < count; ++i) check(close(files[i]) == 0, "close adapter descriptor");
#endif
}

static int bound_socket(struct sockaddr_in *address) {
    socklen_t length = sizeof(*address);
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    check(fd >= 0 && bind(fd, (struct sockaddr *)address, length) == 0, "bind socket");
    check(fcntl(fd, F_GETFD) == FD_CLOEXEC && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, "F_GETFD socket");
    check(getsockname(fd, (struct sockaddr *)address, &length) == 0, "bound address");
    return fd;
}

/// The descriptor was a socket with this address, and is `regular.txt` now.
static void check_replaced_socket(int fd, struct sockaddr_in *address) {
    char text[8] = {0};
    int type;
    socklen_t length = sizeof(type);
    errno = 0;
    check(getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &length) == -1 && errno == ENOTSOCK, "replaced socket");
    check(lseek(fd, 0, SEEK_SET) == 0 && read(fd, text, 7) == 7 && strcmp(text, "regular") == 0, "read replaced socket");
    // The address is free, so the socket is closed.
    int other = bound_socket(address);
    check(other != fd && close(other) == 0, "other socket");
}

static void test_replace_socket(void) {
    for (int i = 0; i < 3; ++i) {
        struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        int fd = bound_socket(&address);
        if (i == 2) {
            FILE *stream = fdopen(fd, "r");
            check(stream && freopen("/files/regular.txt", "r", stream) == stream && fileno(stream) == fd, "freopen socket");
            check_replaced_socket(fd, &address);
            check(fclose(stream) == 0, "close stream");
        } else {
            int file = open("/files/regular.txt", O_RDONLY);
            check(file >= 0, "open file for socket");
            check((i ? __wasi_fd_renumber(file, fd) : __wasilibc_fd_renumber(file, fd)) == 0, "file replaces socket");
            errno = 0;
            check(close(file) == -1 && errno == EBADF, "old descriptor of file");
            check_replaced_socket(fd, &address);
            check(fcntl(fd, F_GETFD) == FD_CLOEXEC, "F_GETFD replaced socket");
            check(close(fd) == 0, "close replaced socket");
        }
        errno = 0;
        check(close(fd) == -1 && errno == EBADF, "replaced socket is closed");
        errno = 0;
        check(fcntl(fd, F_GETFD) == -1 && errno == EBADF, "F_GETFD closed socket");
    }

    // These change nothing.
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    int fd = bound_socket(&address), other = socket(AF_INET, SOCK_DGRAM, 0);
    int file = open("/files/regular.txt", O_RDONLY), closed = open("/files/regular.txt", O_RDONLY);
    check(other >= 0 && file >= 0 && closed >= 0 && close(closed) == 0, "descriptors");
    errno = 0;
    check(__wasilibc_fd_renumber(closed, fd) == -1 && errno == EBADF, "closed descriptor for socket");
    check(__wasilibc_fd_renumber(fd, fd) == 0, "socket for itself");
#ifdef __wasip2__
    const int targets[] = {STDIN_FILENO, file, closed, other};
    for (int i = 0; i < 4; ++i) {
        errno = 0;
        check(__wasilibc_fd_renumber(fd, targets[i]) == -1 && errno == ENOTSUP, "socket for another descriptor");
    }
    char byte;
    check(read(file, &byte, 1) == 1 && byte == 'r' && socket_error(other) == 0, "other descriptors");
#else
    check(__wasilibc_fd_renumber(fd, file) == 0, "socket for a file");
    fd = file;
    file = -1;
#endif
    struct sockaddr_in name;
    socklen_t length = sizeof(name);
    check(getsockname(fd, (struct sockaddr *)&name, &length) == 0 && name.sin_port == address.sin_port, "same socket");
    check(close(fd) == 0 && close(other) == 0 && (file < 0 || close(file) == 0), "close descriptors");
}

static void test_socket_errors(void) {
    int file = open("/files/regular.txt", O_RDONLY);
    check(file >= 0, "open nonsocket descriptor");
    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    socklen_t address_len = sizeof(address);
    int value = 0;
    socklen_t value_len = sizeof(value);
    fd_set read_set;
    fd_set write_set;
    errno = 0;
    check(bind(file, (struct sockaddr *)&address, sizeof(address)) == -1 && errno == ENOTSOCK,
          "bind nonsocket");
    errno = 0;
    check(listen(file, 1) == -1 && errno == ENOTSOCK, "listen nonsocket");
    errno = 0;
    check(shutdown(file, SHUT_RDWR) == -1 && errno == ENOTSOCK, "shutdown nonsocket");
    errno = 0;
    check(getsockname(file, (struct sockaddr *)&address, &address_len) == -1 && errno == ENOTSOCK,
          "getsockname nonsocket");
    errno = 0;
    check(getsockopt(file, SOL_SOCKET, SO_TYPE, &value, &value_len) == -1 && errno == ENOTSOCK,
          "getsockopt nonsocket");
    check(close(file) == 0, "close nonsocket descriptor");
    errno = 0;
    check(listen(file, 1) == -1 && errno == EBADF, "listen closed descriptor");

    int unconnected = socket(AF_INET, SOCK_STREAM, 0);
    check(unconnected >= 0, "unconnected TCP socket");
    errno = 0;
    check(shutdown(unconnected, SHUT_RDWR) == -1 && errno == ENOTCONN,
          "shutdown unconnected TCP socket");
    check(listen(unconnected, 4) == 0, "listen with implicit bind");
    address_len = sizeof(address);
    check(getsockname(unconnected, (struct sockaddr *)&address, &address_len) == 0 &&
              address.sin_port != 0,
          "implicit listen address");
    check(close(unconnected) == 0, "close implicit listener");

    address.sin_port = htons(9);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int refused_client = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    check(refused_client >= 0, "refused client socket");
    errno = 0;
    int refused_result = connect(refused_client, (struct sockaddr *)&address, sizeof(address));
    check(refused_result == -1 &&
              (errno == EINPROGRESS || errno == EAGAIN || errno == ECONNREFUSED),
          "start refused connect");
    int refused_immediate = errno == ECONNREFUSED;
    short refused_events = POLLOUT | POLLERR;
    if (!refused_immediate) {
        struct pollfd refused_poll = {.fd = refused_client, .events = POLLOUT};
        refused_events = 0;
        for (int attempt = 0; attempt < 50 &&
             (refused_events & (POLLOUT | POLLERR)) != (POLLOUT | POLLERR);
             ++attempt) {
            refused_poll.revents = 0;
            check(poll(&refused_poll, 1, 100) >= 0, "wait refused connection");
            refused_events |= refused_poll.revents;
        }
    }
#ifdef __wasip2__
    check((refused_events & (POLLOUT | POLLERR)) == (POLLOUT | POLLERR),
          "poll refused connection");
#else
    check((refused_events & POLLERR) != 0, "poll refused connection");
#endif
    if (!refused_immediate) {
        FD_ZERO(&read_set);
        FD_ZERO(&write_set);
        FD_SET(refused_client, &read_set);
        FD_SET(refused_client, &write_set);
        struct timeval refused_timeout = {.tv_sec = 5};
        check(select(refused_client + 1, &read_set, &write_set, NULL, &refused_timeout) > 0,
              "select refused connection");
        check(FD_ISSET(refused_client, &read_set) || FD_ISSET(refused_client, &write_set),
              "refused select readiness");
    }
    value = 0;
    value_len = sizeof(value);
    check(getsockopt(refused_client, SOL_SOCKET, SO_ERROR, &value, &value_len) == 0 &&
              (refused_immediate || value == ECONNREFUSED),
          "SO_ERROR refused connection");
    close(refused_client);

#ifdef __wasip2__
    refused_client = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    errno = 0;
    if (connect(refused_client, (struct sockaddr *)&address, sizeof(address)) == -1 && errno == EINPROGRESS)
        check(poll_one(refused_client, 0, 5000) == (POLLERR | POLLHUP), "poll refused connection for errors only");
    close(refused_client);
#endif
}

static void connect_pair(int *client, int *peer) {
    struct sockaddr_in address;
    int listener = make_listener(&address);
    *client = socket(AF_INET, SOCK_STREAM, 0);
    check(*client >= 0 && connect(*client, (struct sockaddr *)&address, sizeof(address)) == 0, "connect pair");
    int fd;
    do fd = accept(listener, NULL, NULL);
    while (fd < 0 && errno == EAGAIN);
    check(fd >= 0, "accept pair");
    int blocking = 0;
    check(ioctl(fd, FIONBIO, &blocking) == 0, "blocking pair");
    *peer = fd;
    close(listener);
}

// A client that sends a request, closes its side, and then waits for the reply.
static void test_reply_after_shutdown(void) {
    int client, peer;
    connect_pair(&client, &peer);
    check(send(client, "request", 7, 0) == 7 && shutdown(client, SHUT_WR) == 0, "send request");
    char data[16];
    check(recv(peer, data, 7, MSG_WAITALL) == 7 && recv(peer, data, 1, 0) == 0, "receive request");
    check(send(peer, "reply", 5, 0) == 5, "send reply");
#ifdef __wasip2__
    check(poll_one(client, POLLOUT, 1000) == POLLOUT, "poll after own shutdown");
#endif
    check(socket_error(client) == 0, "no error after own shutdown");
    check(poll_one(client, POLLIN, 5000) == POLLIN, "poll reply");
    check(recv(client, data, 5, MSG_WAITALL) == 5 && memcmp(data, "reply", 5) == 0, "receive reply");
    errno = 0;
    check(send(client, "x", 1, 0) == -1 && errno == EPIPE, "send after own shutdown");
    close(client);
    close(peer);
}

static void test_peek(void) {
    int client, peer;
    connect_pair(&client, &peer);
    check(send(client, "abcdef", 6, 0) == 6, "send for peek");
    check(poll_one(peer, POLLIN, 5000) == POLLIN, "poll for peek");
#ifdef __wasip2__
    char first[2], second[9];
    struct iovec buffers[] = {{first, sizeof(first)}, {second, sizeof(second)}};
    struct msghdr message = {.msg_iov = buffers, .msg_iovlen = 2};
    check(recvmsg(peer, &message, MSG_PEEK) == 6 && memcmp(first, "ab", 2) == 0 && memcmp(second, "cdef", 4) == 0,
          "peek into two buffers");
    struct timeval timeout = {.tv_usec = 200000};
    check(setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0, "peek timeout");
    struct timespec start, end;
    clock_gettime(CLOCK_MONOTONIC, &start);
    check(recv(peer, second, sizeof(second), MSG_PEEK | MSG_WAITALL) == 6, "peek for more than there is");
    clock_gettime(CLOCK_MONOTONIC, &end);
    check((end.tv_sec - start.tv_sec) * 1000 + (end.tv_nsec - start.tv_nsec) / 1000000 >= 150, "peek waits");
#endif
    close(client);
    close(peer);
}

// The first call after a connection that was started without waiting may be `send` or `connect`.
static void test_finish_connect(void) {
#ifdef __wasip2__
    struct sockaddr_in address;
    int listener = make_listener(&address);
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    int connected = connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0;
    check(connected || errno == EINPROGRESS, "start connect");
    ssize_t sent = -1;
    for (int attempt = 0; attempt < 500 && sent < 0; ++attempt) {
        sent = send(fd, "x", 1, 0);
        if (sent < 0) check(errno == EAGAIN, "send while connecting");
        if (sent < 0) wait_ms(10);
    }
    check(sent == 1, "send finishes connect");
    close(fd);

    fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    connect(fd, (struct sockaddr *)&address, sizeof(address));
    int nonblocking = 0;
    check(ioctl(fd, FIONBIO, &nonblocking) == 0 && send(fd, "x", 1, 0) == 1, "blocking send waits for connect");
    close(fd);
    close(listener);

    fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    errno = 0;
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) == -1 && errno == EINPROGRESS) {
        check(poll_one(fd, POLLOUT, 5000) & POLLERR, "poll refused connection");
        errno = 0;
        check(connect(fd, (struct sockaddr *)&address, sizeof(address)) == -1 && errno == ECONNREFUSED,
              "connect reports the refused connection");
    }
    close(fd);
#endif
}

static void test_select_closed_socket(void) {
    int open_fd = socket(AF_INET, SOCK_DGRAM, 0);
    int closed_fd = socket(AF_INET, SOCK_DGRAM, 0);
    check(open_fd >= 0 && closed_fd >= 0 && close(closed_fd) == 0, "sockets for select");
    fd_set reads;
    FD_ZERO(&reads);
    FD_SET(open_fd, &reads);
    FD_SET(closed_fd, &reads);
    struct timeval timeout = {0};
    errno = 0;
    check(select(FD_SETSIZE, &reads, NULL, NULL, &timeout) == -1 && errno == EBADF, "select closed socket");

    // The error set is allowed, and empty afterwards.
    fd_set errors;
    FD_ZERO(&reads);
    FD_ZERO(&errors);
    FD_SET(open_fd, &reads);
    FD_SET(open_fd, &errors);
    check(select(FD_SETSIZE, &reads, NULL, &errors, &timeout) == 0 && !FD_ISSET(open_fd, &errors), "select errors");
    close(open_fd);
}

static void test_udp_errors(void) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    check(poll_one(fd, POLLIN, 0) == 0, "poll new UDP socket");

    // Find a port that nothing uses.
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t length = sizeof(address);
    int unused = socket(AF_INET, SOCK_DGRAM, 0);
    check(bind(unused, (struct sockaddr *)&address, length) == 0 &&
              getsockname(unused, (struct sockaddr *)&address, &length) == 0 && close(unused) == 0,
          "unused port");
    check(connect(fd, (struct sockaddr *)&address, length) == 0 && send(fd, "x", 1, 0) == 1, "send to unused port");
    check(poll_one(fd, POLLIN, 5000) & POLLERR, "poll refused datagram");
    char byte;
    errno = 0;
    check(recv(fd, &byte, 1, 0) == -1 && errno == ECONNREFUSED, "receive after refused datagram");
    close(fd);
}

static void test_descriptor_reuse(void) {
    enum { count = 5000 };
    for (int i = 0; i < count; ++i) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        check(fd >= 0, "open many sockets");
        check(close(fd) == 0, "close many sockets");
    }
}

/// Sockets and files get the descriptor of a standard stream that is closed.
static void test_closed_stdin(void) {
#ifdef __wasip2__
    char text[8];
    struct stat info;
    check(close(STDIN_FILENO) == 0, "close stdin");
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    int fd = bound_socket(&address), other = socket(AF_INET, SOCK_DGRAM, 0);
    check(fd == STDIN_FILENO && other > STDERR_FILENO, "socket for stdin");
    check(poll_one(fd, POLLIN, 0) == 0, "no input");
    check(sendto(other, "text", 4, 0, (struct sockaddr *)&address, sizeof(address)) == 4, "send to stdin");
    check(poll_one(fd, POLLIN, 5000) == POLLIN, "poll stdin");
    check(read(fd, text, sizeof(text)) == 4 && memcmp(text, "text", 4) == 0, "read from stdin");
    // A file does not get the same descriptor.
    int file = open("/files/regular.txt", O_RDONLY);
    check(file > STDERR_FILENO && read(file, text, 7) == 7 && memcmp(text, "regular", 7) == 0, "file next to stdin");
    check(fstat(fd, &info) == 0 && S_ISSOCK(info.st_mode) && socket_error(fd) == 0, "stdin is still a socket");
    check(__wasilibc_fd_renumber(file, fd) == 0, "file replaces socket");
    check_replaced_socket(fd, &address);
    check(close(fd) == 0 && socket(AF_INET, SOCK_STREAM, 0) == fd && close(fd) == 0, "socket for stdin again");
    errno = 0;
    check(close(fd) == -1 && errno == EBADF && close(other) == 0, "stdin is closed");
    check(open("/files/regular.txt", O_RDONLY) == fd && getchar() == 'r', "file for stdin");
#endif
}

static void test_network_denied(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    check(fd >= 0, "denied socket");
    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_port = htons(9),
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    errno = 0;
    check(bind(fd, (struct sockaddr *)&address, sizeof(address)) == -1 && errno != 0, "bind without network");
    errno = 0;
    check(connect(fd, (struct sockaddr *)&address, sizeof(address)) == -1 && errno != 0, "connect without network");
    errno = 0;
    check(accept(fd, NULL, NULL) == -1 && errno != 0, "accept without network");
    struct addrinfo *addresses = NULL;
    check(getaddrinfo("localhost", "80", NULL, &addresses) != 0, "DNS without network");
    check(addresses == NULL, "denied DNS result");
    check(close(fd) == 0, "close denied socket");
    puts("denied");
}

static int connect_test_server(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    check(fd >= 0, "test server socket");
    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_port = htons((uint16_t)port),
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    check(connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0, "connect test server");
    return fd;
}

enum { stream_size = 5000000 };

static char *make_stream(void) {
    char *data = malloc(stream_size);
    check(data != NULL, "allocate stream");
    for (size_t i = 0; i < stream_size; ++i) data[i] = (char)(i % 251);
    return data;
}

static void test_send_exit(int port) {
    int fd = connect_test_server(port);
    check(send(fd, make_stream(), stream_size, 0) == stream_size, "blocking send before exit");
}

// After a timeout, the program sends the rest again. The server checks that nothing arrives twice.
static void test_send_timeout(int port) {
    int fd = connect_test_server(port);
    struct timeval timeout = {.tv_usec = 20000};
    check(setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) == 0, "SO_SNDTIMEO");
    char *data = make_stream();
    int timeouts = 0;
    for (size_t sent = 0; sent < stream_size;) {
        size_t rest = stream_size - sent;
        ssize_t n = send(fd, data + sent, rest < 200000 ? rest : 200000, 0);
        if (n < 0) {
            check(errno == EAGAIN, "send timeout");
            ++timeouts;
        } else {
            sent += (size_t)n;
        }
    }
    check(timeouts > 0, "the server is slow enough for a timeout");
    close(fd);
}

// `poll` must neither take the whole stream from the host nor become slow.
static void test_poll_stream(int port) {
    int fd = connect_test_server(port);
    struct timespec start, end;
    clock_gettime(CLOCK_MONOTONIC, &start);
    size_t total = 0;
    for (;;) {
        unsigned char data[4096];
        check(poll_one(fd, POLLIN, 10000) & POLLIN, "poll stream");
        ssize_t n = recv(fd, data, sizeof(data), 0);
        check(n >= 0, "receive stream");
        if (n == 0) break;
        for (ssize_t i = 0; i < n; ++i) check(data[i] == (total + (size_t)i) % 251, "stream contents");
        total += (size_t)n;
        check(__builtin_wasm_memory_size(0) < 512, "memory for a stream");
    }
    clock_gettime(CLOCK_MONOTONIC, &end);
    check(total == 8000000, "stream length");
    check(end.tv_sec - start.tv_sec < 10, "stream speed");
}

static void test_send_flush_error(int port) {
    int fd = connect_test_server(port);
    check(send(fd, "x", 1, 0) == 1, "reset handshake");
    wait_ms(300);
    char *data = make_stream();
    errno = 0;
    ssize_t result = send(fd, data, stream_size, 0);
    if (result >= 0) result = send(fd, data, 1, 0);
    check(result == -1 && (errno == ECONNRESET || errno == EPIPE), "send after reset");
}

static void check_reset(int fd) {
    char byte;
    errno = 0;
    check(recv(fd, &byte, 1, 0) == -1 && errno == ECONNRESET, "recv reset connection");
    check(recv(fd, &byte, 1, 0) == 0, "recv reports a reset once");
}

static void test_reset_connection(int port) {
    int fd = connect_test_server(port);
    check(send(fd, "x", 1, 0) == 1, "reset handshake");
    wait_ms(300);
    int events = poll_one(fd, POLLIN | POLLOUT, 5000);
    check((events & (POLLIN | POLLOUT | POLLERR)) == (POLLIN | POLLOUT | POLLERR), "poll reset connection");
    fd_set reads, writes;
    FD_ZERO(&reads);
    FD_ZERO(&writes);
    FD_SET(fd, &reads);
    FD_SET(fd, &writes);
    struct timeval timeout = {.tv_sec = 1};
    check(select(fd + 1, &reads, &writes, NULL, &timeout) == 2, "select reset connection");
    check_reset(fd);
}

static void test_data_before_reset(int port) {
    int fd = connect_test_server(port);
    check(send(fd, "x", 1, 0) == 1, "reset handshake");
    check(poll_one(fd, POLLIN, 5000) == POLLIN, "poll data before reset");
    wait_ms(1000);
    check(poll_one(fd, POLLIN | POLLOUT, 5000) & POLLIN, "poll data and reset");
    char data[8];
    check(recv(fd, data, sizeof(data), 0) == 4 && memcmp(data, "data", 4) == 0, "recv data before reset");
    check_reset(fd);
}

// The reply is not complete if the connection breaks during a large upload.
static void test_reset_during_upload(int port) {
    int fd = connect_test_server(port);
    char *data = make_stream();
    for (int i = 0; i < 4; ++i)
        if (send(fd, data, stream_size, 0) != stream_size) break;
    char reply[8];
    size_t received = 0;
    ssize_t n;
    errno = 0;
    while ((n = recv(fd, reply + received, sizeof(reply) - received, 0)) > 0) received += (size_t)n;
    check(n == -1 && errno == ECONNRESET, "recv after a broken upload");
}

// Here `send` reports the broken connection, so that the reply ends normally.
static void test_rejected_upload(int port) {
    int fd = connect_test_server(port);
    char *data = make_stream();
    while (send(fd, data, stream_size, 0) >= 0) {
    }
    char reply[8];
    check(recv(fd, reply, sizeof(reply), MSG_WAITALL) == 4, "reply to a rejected upload");
    check(recv(fd, reply, sizeof(reply), 0) == 0, "end of the reply to a rejected upload");
}

static void test_connect_timeout(int port) {
    int clients[32];
    int count = 0;
    int timed_out = 0;
    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_port = htons((uint16_t)port),
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    for (; count < (int)(sizeof(clients) / sizeof(clients[0])); ++count) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        check(fd >= 0, "timeout client socket");
        struct timeval timeout = {.tv_sec = 0, .tv_usec = 100000};
        check(setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) == 0,
              "connect send timeout");
        errno = 0;
        if (connect(fd, (struct sockaddr *)&address, sizeof(address)) == -1) {
            timed_out = errno == ETIMEDOUT;
            close(fd);
            break;
        }
        clients[count] = fd;
    }
    for (int i = 0; i < count; ++i) close(clients[i]);
    check(timed_out, "blocking connect timeout");
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "network-denied") == 0) {
        test_network_denied();
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "mixed-only") == 0) {
#ifdef __wasip2__
        test_mixed_poll();
#endif
        puts("ok");
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "mixed-delayed") == 0) {
        test_delayed_stdin();
        puts("ok");
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "stdin-zero-no-socket") == 0) {
        test_delayed_stdin_zero(0);
        puts("ok");
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "stdin-zero-socket") == 0) {
        test_delayed_stdin_zero(1);
        puts("ok");
        return 0;
    }
    if (argc > 2) {
        const struct {
            const char *name;
            void (*run)(int port);
        } cases[] = {
            {"send-exit", test_send_exit},
            {"send-timeout", test_send_timeout},
            {"poll-stream", test_poll_stream},
            {"send-flush-error", test_send_flush_error},
            {"reset-connection", test_reset_connection},
            {"data-before-reset", test_data_before_reset},
            {"reset-during-upload", test_reset_during_upload},
            {"rejected-upload", test_rejected_upload},
            {"connect-timeout", test_connect_timeout},
        };
        for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
            if (strcmp(argv[1], cases[i].name) != 0) continue;
            cases[i].run(atoi(argv[2]));
            return 0;
        }
        fail(argv[1]);
    }
    check(poll(NULL, 0, 0) == 0, "empty poll list");
#ifdef __wasip2__
    test_mixed_poll();
#endif
    test_replace_socket();
    test_file_socket_descriptor_ranges();
#ifdef __wasip2__
    // The adapter has a larger table for files now.
    test_replace_socket();
#endif
    test_socket_errors();
    test_reply_after_shutdown();
    test_peek();
    test_finish_connect();
    test_select_closed_socket();
    test_udp_errors();
    test_descriptor_reuse();
    test_dns();
    test_tcp();
    test_close_with_pending_data();
    test_udp_family(AF_INET);
    test_udp_family(AF_INET6);
    test_closed_stdin();
    puts("ok");
    return 0;
}
