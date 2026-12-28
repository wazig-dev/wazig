#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <unistd.h>

static void fail(const char *what) {
    fprintf(stderr, "%s: errno=%d (%s)\n", what, errno, strerror(errno));
    exit(1);
}

static void check(int ok, const char *what) {
    if (!ok) fail(what);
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
    errno = 0;
    check(poll(before, 5, 0) == -1 && errno == ENOSYS, "poll files before socket");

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
    errno = 0;
    check(poll(mixed, 5, 0) == -1 && errno == ENOSYS, "poll only files after socket");

    fd_set read_set;
    fd_set write_set;
    FD_ZERO(&read_set);
    FD_ZERO(&write_set);
    FD_SET(regular, &read_set);
    FD_SET(STDOUT_FILENO, &write_set);
    struct timeval zero = {0};
    errno = 0;
    check(select(regular + 1, &read_set, &write_set, NULL, &zero) == -1 && errno == ENOSYS,
          "select files after socket");

    FD_ZERO(&read_set);
    FD_SET(closed, &read_set);
    errno = 0;
    check(select(closed + 1, &read_set, NULL, NULL, &zero) == -1 && errno == ENOSYS,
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
    if (!with_socket) {
        errno = 0;
        check(poll(fds, 1, 0) == -1 && errno == ENOSYS, "zero-timeout stdin without socket");
        check(close(socket_fd) == 0, "close omitted zero-timeout stdin socket");
        return;
    }
    int ready = 0;
    for (int attempt = 0; attempt < 1000 && !ready; ++attempt) {
        ready = poll(fds, with_socket ? 2 : 1, 0);
        check(ready >= 0, "poll zero-timeout stdin");
        if (!ready) usleep(1000);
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

    check(connect(client, (struct sockaddr *)&address, sizeof(address)) < 0 && errno == EINPROGRESS,
          "nonblocking connect");

    struct pollfd fds[2] = {
        {.fd = listener, .events = POLLIN},
        {.fd = client, .events = POLLOUT},
    };
    int listener_ready = 0;
    int client_ready = 0;
    for (int attempt = 0; attempt < 50 && (!listener_ready || !client_ready); ++attempt) {
        fds[0].events = listener_ready ? 0 : POLLIN;
        fds[1].events = client_ready ? 0 : POLLOUT;
        check(poll(fds, 2, 100) >= 0, "poll connect");
        listener_ready |= (fds[0].revents & POLLIN) != 0;
        client_ready |= (fds[1].revents & POLLOUT) != 0;
    }
    check(listener_ready, "listener readable");
    check(client_ready, "client writable");

    int socket_error = -1;
    socklen_t socket_error_len = sizeof(socket_error);
    check(getsockopt(client, SOL_SOCKET, SO_ERROR, &socket_error, &socket_error_len) == 0, "SO_ERROR");
    check(socket_error == 0, "connect completed");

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
    ssize_t vector_read = readv(peer, read_iov, 2);
    check(vector_read > 0, "readv tcp");
    if ((size_t)vector_read < sizeof(vector_out)) {
        check(read(peer, vector_out + vector_read, sizeof(vector_out) - (size_t)vector_read) ==
                  (ssize_t)(sizeof(vector_out) - (size_t)vector_read),
              "finish vector read");
    }
    check(memcmp(first, vector_out, sizeof(first) - 1) == 0 &&
              memcmp(second, vector_out + sizeof(first) - 1, sizeof(second)) == 0,
          "vector contents");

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
    fds[0] = (struct pollfd){.fd = peer, .events = POLLIN};
    check(poll(fds, 1, 5000) == 1, "poll peer close");
#ifndef __wasip3__
    check((fds[0].revents & POLLHUP) != 0, "peer hangup");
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

    const char message[] = "udp";
    check(sendto(client, message, sizeof(message), 0, (struct sockaddr *)&storage, length) == sizeof(message),
          "sendto udp");
    struct pollfd pollfd = {.fd = server, .events = POLLIN};
    check(poll(&pollfd, 1, 5000) == 1 && (pollfd.revents & POLLIN), "poll udp");
    char buffer[16] = {0};
    struct sockaddr_storage source;
    socklen_t source_len = sizeof(source);
    check(recvfrom(server, buffer, sizeof(buffer), 0, (struct sockaddr *)&source, &source_len) == sizeof(message),
          "recvfrom udp");
    check(memcmp(message, buffer, sizeof(message)) == 0, "udp contents");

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
    check(send(client, message, sizeof(message), 0) == sizeof(message), "send connected udp");
    check(recv(server, buffer, sizeof(buffer), 0) == sizeof(message), "recv connected udp");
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
}

static void test_descriptor_reuse(void) {
    enum { count = 5000 };
    for (int i = 0; i < count; ++i) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        check(fd >= 0, "open many sockets");
        check(close(fd) == 0, "close many sockets");
    }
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
#ifdef __wasip2__
    test_mixed_poll();
#endif
    test_descriptor_reuse();
    test_dns();
    test_tcp();
    test_close_with_pending_data();
    test_udp_family(AF_INET);
    test_udp_family(AF_INET6);
    puts("ok");
    return 0;
}
