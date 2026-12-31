// Functions that wasi-libc defines on every version of WASI.
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <regex.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>
#include <wchar.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            printf("%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            exit(1); \
        } \
    } while (0)

#define CHECK_FAILS(call, error) \
    do { \
        errno = 0; \
        CHECK((call) == -1); \
        CHECK(errno == (error)); \
    } while (0)

static void test_descriptors(void) {
    int fd = open("/files/file-with-a-long-name-0.txt", O_RDONLY);
    CHECK(fd >= 0);
    CHECK_FAILS(dup(fd), ENOTSUP);
    CHECK_FAILS(dup2(fd, fd + 1), ENOTSUP);
    CHECK_FAILS(dup3(fd, fd + 1, 0), ENOTSUP);
    CHECK_FAILS(dup3(fd, fd + 1, O_CLOEXEC), ENOTSUP);
    CHECK_FAILS(dup3(fd, fd + 1, O_NONBLOCK), EINVAL);

    int fds[2] = {-2, -3};
    CHECK_FAILS(pipe(fds), ENOTSUP);
    CHECK_FAILS(pipe2(fds, 0), ENOTSUP);
    CHECK_FAILS(pipe2(fds, O_CLOEXEC | O_NONBLOCK), ENOTSUP);
    CHECK_FAILS(pipe2(fds, O_APPEND), EINVAL);
    CHECK(fds[0] == -2 && fds[1] == -3);

    char buffer[8];
    CHECK(read(fd, buffer, sizeof(buffer)) == 5);
    CHECK(posix_close(fd, 0) == 0);
    CHECK_FAILS(posix_close(fd, 0), EBADF);
    CHECK_FAILS(read(fd, buffer, sizeof(buffer)), EBADF);
}

static void test_standard_streams(void) {
    for (int fd = 0; fd <= 2; fd++) {
        struct stat info;
        CHECK(fstat(fd, &info) == 0 && !S_ISREG(info.st_mode) && !S_ISDIR(info.st_mode) && info.st_size == 0);
    }
}

static void test_hostname(void) {
    char name[HOST_NAME_MAX + 1];
    struct utsname uts;
    CHECK(uname(&uts) == 0);
    CHECK(gethostname(name, sizeof(name)) == 0);
    CHECK(strcmp(name, "(none)") == 0 && strcmp(name, uts.nodename) == 0);

    // A name that does not fit is truncated.
    memset(name, 'x', sizeof(name));
    CHECK(gethostname(name, 7) == 0 && memcmp(name, "(none)\0x", 8) == 0);
    memset(name, 'x', sizeof(name));
    CHECK(gethostname(name, 6) == 0 && memcmp(name, "(none\0x", 7) == 0);
    memset(name, 'x', sizeof(name));
    CHECK(gethostname(name, 1) == 0 && memcmp(name, "\0x", 2) == 0);
    memset(name, 'x', sizeof(name));
    CHECK(gethostname(name, 0) == 0 && name[0] == 'x');
}

static struct in_addr in(uint32_t addr) {
    return (struct in_addr){.s_addr = addr};
}

static void test_inet(void) {
    CHECK(inet_addr("1.2.3.4") == htonl(0x01020304));
    CHECK(inet_addr("0x7f.1") == htonl(0x7f000001));
    CHECK(inet_addr("1.2.3.256") == INADDR_NONE);
    CHECK(inet_addr("") == INADDR_NONE);
    CHECK(inet_network("1.2.3.4") == 0x01020304);
    CHECK(inet_network("1.2.3.x") == INADDR_NONE);

    char *first = inet_ntoa(in(htonl(0x01020304)));
    CHECK(strcmp(first, "1.2.3.4") == 0);
    CHECK(strcmp(inet_ntoa(in(INADDR_NONE)), "255.255.255.255") == 0);
    CHECK(strcmp(first, "255.255.255.255") == 0);

    CHECK(inet_makeaddr(0x7f, 0x000001).s_addr == 0x7f000001);
    CHECK(inet_makeaddr(0xff, 0).s_addr == 0xff000000);
    CHECK(inet_makeaddr(0x100, 0x0304).s_addr == 0x01000304);
    CHECK(inet_makeaddr(0xffff, 0x0304).s_addr == 0xffff0304);
    CHECK(inet_makeaddr(0x10000, 0x04).s_addr == 0x01000004);
    CHECK(inet_makeaddr(0xc0a801, 0x04).s_addr == 0xc0a80104);

    CHECK(inet_netof(in(0x7f020304)) == 0x7f && inet_lnaof(in(0x7f020304)) == 0x020304);
    CHECK(inet_netof(in(0x80020304)) == 0x8002 && inet_lnaof(in(0x80020304)) == 0x0304);
    CHECK(inet_netof(in(0xbf020304)) == 0xbf02 && inet_lnaof(in(0xbf020304)) == 0x0304);
    CHECK(inet_netof(in(0xc0020304)) == 0xc00203 && inet_lnaof(in(0xc0020304)) == 0x04);
}

static void test_regex(void) {
    regex_t regex;
    regmatch_t groups[3];
    CHECK(regcomp(&regex, "(a+)([ab]+)\\+", REG_EXTENDED) == 0);
    CHECK(regexec(&regex, "xaaab+", 3, groups, 0) == 0);
    CHECK(groups[0].rm_so == 1 && groups[0].rm_eo == 6);
    CHECK(groups[1].rm_so == 1 && groups[1].rm_eo == 4);
    CHECK(groups[2].rm_so == 4 && groups[2].rm_eo == 5);
    regfree(&regex);
}

static void test_file_lock(void) {
    flockfile(stdout);
    CHECK(ftrylockfile(stdout) == 0);
    putchar_unlocked('o');
    funlockfile(stdout);
    putchar_unlocked('k');
    funlockfile(stdout);
    CHECK(ftrylockfile(stdout) == 0);
    funlockfile(stdout);
    putchar('\n');
}

static void test_time_zone_name(void) {
    // The name is not from libc.
    char name[] = "XYZ";
    struct tm time = {.tm_zone = name};
    char text[8];
    CHECK(strftime(text, sizeof(text), "[%Z]", &time) == 5 && strcmp(text, "[XYZ]") == 0);
    wchar_t wide[8];
    CHECK(wcsftime(wide, 8, L"[%Z]", &time) == 5 && wcscmp(wide, L"[XYZ]") == 0);
}

static void test_strerror(void) {
    CHECK(strcmp(strerror(0), "Success") == 0);
    CHECK(strcmp(strerror(1000), "Success") == 0);
}

static long long now(clockid_t clock) {
    struct timespec time;
    CHECK(clock_gettime(clock, &time) == 0);
    return time.tv_sec * 1000000000LL + time.tv_nsec;
}

#define CHECK_SLEEPS(call) \
    do { \
        long long start = now(CLOCK_MONOTONIC); \
        CHECK((call) == 0); \
        long long duration = now(CLOCK_MONOTONIC) - start; \
        CHECK(duration >= 19 * 1000000LL && duration < 10 * 1000000000LL); \
    } while (0)

static void test_sleep(void) {
    const clockid_t clocks[] = {CLOCK_MONOTONIC, CLOCK_REALTIME};
    const struct timespec duration = {.tv_nsec = 20 * 1000000};
    CHECK_SLEEPS(usleep(20 * 1000));
    CHECK_SLEEPS(nanosleep(&duration, NULL));
    for (int i = 0; i < 2; i++) {
        CHECK_SLEEPS(clock_nanosleep(clocks[i], 0, &duration, NULL));
        long long end = now(clocks[i]) + duration.tv_nsec;
        struct timespec time = {.tv_sec = end / 1000000000, .tv_nsec = end % 1000000000};
        CHECK(clock_nanosleep(clocks[i], TIMER_ABSTIME, &time, NULL) == 0);
        CHECK(now(clocks[i]) >= end - 1000000);
        // This time is over.
        CHECK(clock_nanosleep(clocks[i], TIMER_ABSTIME, &time, NULL) == 0);
    }
    CHECK_SLEEPS(sleep(1));
}

static void test_realloc(void) {
    // Each block has pages of its own, until it is small.
    static const size_t sizes[] = {40000, 100, 70000, 40000, 300000, 100000, 20};
    size_t pages = __builtin_wasm_memory_size(0);
    for (int i = 0; i < 200; i++) {
        char *block = NULL;
        for (int j = 0; j < 7; j++) {
            CHECK((block = realloc(block, sizes[j])) != NULL && (j == 0 || memcmp(block, "content", 8) == 0));
            strcpy(block, "content");
            block[sizes[j] - 1] = 0;
        }
        free(block);
    }
    CHECK(__builtin_wasm_memory_size(0) - pages < 40);
}

int main(void) {
    test_realloc();
    test_descriptors();
    test_standard_streams();
    test_hostname();
    test_inet();
    test_regex();
    test_file_lock();
    test_time_zone_name();
    test_strerror();
    test_sleep();
    return 0;
}