// Functions of musl that wazig has in Zig, and that were wrong on some targets or on all.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <ftw.h>
#include <glob.h>
#include <locale.h>
#include <mqueue.h>
#include <poll.h>
#include <pthread.h>
#include <pty.h>
#include <regex.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/membarrier.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/sem.h>
#include <sys/shm.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <sys/timerfd.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <syslog.h>
#include <threads.h>
#include <time.h>
#include <unistd.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            fprintf(stderr, "%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            exit(1); \
        } \
    } while (0)

static int wait_for(pid_t pid) {
    int status;
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid);
    return status;
}

// A cancellation stays pending, so that needs a process of its own.
static int fork_and_wait(void (*function)(void)) {
    pid_t pid = fork();
    if (pid == 0) {
        function();
        _exit(42); // Cancellation of the last thread would be `exit(0)`.
    }
    return wait_for(pid);
}

// A terminal gets each line at once. This has to be the first test, because `stdout` finds that out only once.
static void test_terminal(void) {
    int terminal, program;
    char text[16] = "";
    CHECK(openpty(&terminal, &program, NULL, NULL, NULL) == 0);
    pid_t pid = fork();
    if (pid == 0) {
        dup2(program, STDOUT_FILENO);
        printf("line\nrest");
        _exit(0);
    }
    CHECK(wait_for(pid) == 0);
    CHECK(fcntl(terminal, F_SETFL, O_NONBLOCK) == 0);
    CHECK(read(terminal, text, sizeof(text) - 1) == 6 && strcmp(text, "line\r\n") == 0);
    close(terminal);
    close(program);
}

static void check_match(const char *pattern, int flags, const char *text, const char *expected) {
    regex_t regex;
    regmatch_t groups[3];
    char result[64] = "";
    CHECK(regcomp(&regex, pattern, flags) == 0);
    CHECK(regexec(&regex, text, 3, groups, 0) == 0);
    for (size_t i = 0; i <= regex.re_nsub; i++)
        sprintf(result + strlen(result), "%d-%d ", (int)groups[i].rm_so, (int)groups[i].rm_eo);
    if (strcmp(result, expected) != 0) {
        fprintf(stderr, "%s: %s instead of %s\n", pattern, result, expected);
        exit(1);
    }
    regfree(&regex);
}

static void test_patterns(void) {
    check_match("a(b+)c", REG_EXTENDED, "xxabbbc", "2-7 3-6 ");
    check_match("(a+)([ab]+)", REG_EXTENDED, "aaab", "0-4 0-3 3-4 ");
    check_match("a\\+b\\|c", REG_EXTENDED, "xa+b|c", "1-6 ");
    check_match("\\(a*\\)\\1b", 0, "b", "0-1 0-0 ");
    check_match("\\(a\\)*\\1b", 0, "b", "0-1 -1--1 ");

    regex_t regex;
    CHECK(regcomp(&regex, "a*a*b", REG_EXTENDED | REG_NOSUB) == 0);
    CHECK(regexec(&regex, "aab", 0, NULL, 0) == 0 && regexec(&regex, "aa", 0, NULL, 0) == REG_NOMATCH);
    regfree(&regex);

    CHECK(fnmatch("a*", "ab/c", FNM_PATHNAME | FNM_LEADING_DIR) == 0);
    CHECK(MB_CUR_MAX == 1 && fnmatch("*??", "\xc3\xa9", 0) == 0);
    CHECK(setlocale(LC_CTYPE, "C.UTF-8") != NULL);
    CHECK(MB_CUR_MAX == 4 && fnmatch("*?", "\xc3\xa9", 0) == 0 && fnmatch("*??", "\xc3\xa9", 0) == FNM_NOMATCH);
    CHECK(fnmatch("*a*", "\xff" "a", FNM_CASEFOLD) == 0 && fnmatch("*[[:alpha:]]*", "\xff" "a", 0) == 0);
    CHECK(setlocale(LC_CTYPE, "C") != NULL);
}

static _Alignas(16) char stack[65536];

static int start(void *argument) {
    // The child can use the libc, also for another process.
    return system("exit 3") == 3 << 8 ? *(int *)argument : 1;
}

static void test_processes(void) {
    int result = 42;
    pid_t pid = clone(start, stack + sizeof(stack), SIGCHLD, &result);
    CHECK(wait_for(pid) == 42 << 8);
    CHECK(clone(start, NULL, SIGCHLD, &result) == -1 && errno == EINVAL);

    sigset_t mask;
    CHECK(system("exit 3") == 3 << 8);
    memset(&mask, 0xff, sizeof(mask));
    CHECK(sigprocmask(SIG_SETMASK, NULL, &mask) == 0 && sigisemptyset(&mask));

    pid = fork();
    if (pid == 0) {
        signal(SIGABRT, SIG_IGN);
        abort();
    }
    CHECK(WTERMSIG(wait_for(pid)) == SIGABRT);

    // The struct is large enough for the times of 32-bit targets.
    struct semid_ds info = {0};
    union { int val; struct semid_ds *buf; } value = {.val = 7}, buffer = {.buf = &info};
    int semaphores = semget(IPC_PRIVATE, 3, IPC_CREAT | 0600);
    CHECK(semaphores >= 0);
    int ok = semctl(semaphores, 0, IPC_STAT, buffer) == 0 && info.sem_nsems == 3 &&
        semctl(semaphores, 1, SETVAL, value) == 0 && semctl(semaphores, 1, GETVAL) == 7;
    CHECK(semctl(semaphores, 0, IPC_RMID) == 0 && ok);

    // This also works if the process didn't register for it.
    CHECK(membarrier(MEMBARRIER_CMD_PRIVATE_EXPEDITED, 0) == 0);

    CHECK(sysconf(_SC_MINSIGSTKSZ) >= MINSIGSTKSZ);
    long page_size = getauxval(AT_PAGESZ);
    CHECK(sysconf(_SC_PAGESIZE) == page_size && getpagesize() == page_size);
}

static void *received_value;

static void on_value(int signal, siginfo_t *info, void *context) {
    received_value = info->si_value.sival_ptr;
}

static void test_queued_signal(void) {
    struct sigaction action = {.sa_sigaction = on_value, .sa_flags = SA_SIGINFO};
    CHECK(sigaction(SIGUSR2, &action, NULL) == 0);
    CHECK(sigqueue(getpid(), SIGUSR2, (union sigval){.sival_ptr = &action}) == 0 && received_value == &action);
    CHECK(sigqueue(getpid(), SIGUSR2, (union sigval){.sival_ptr = NULL}) == 0 && received_value == NULL);
}

static void test_printf(void) {
    char text[64];
    snprintf(text, sizeof(text), "%p %p %6p", (void *)0x1234, NULL, (void *)1);
    CHECK(strcmp(text, "0x1234 0    0x1") == 0);
}

static void *nothing(void *argument) {
    return argument;
}

static void notify(union sigval value) {
    exit(*(int *)value.sival_ptr);
}

// `setuid` waits until each thread has handled a signal, also the one that waits for the message.
static void test_notification(void) {
    struct mq_attr attributes = {.mq_maxmsg = 1, .mq_msgsize = 1};
    int result = 0;
    struct sigevent event = {.sigev_notify = SIGEV_THREAD, .sigev_notify_function = notify, .sigev_value.sival_ptr = &result};
    pthread_t thread;
    char name[32];
    snprintf(name, sizeof(name), "/musl-functions-%d", (int)getpid());
    mqd_t queue = mq_open(name, O_CREAT | O_EXCL | O_RDWR, 0600, &attributes);
    CHECK(queue >= 0 && mq_unlink(name) == 0);
    // `setuid` needs no signals in a process that never had a second thread.
    CHECK(pthread_create(&thread, NULL, nothing, NULL) == 0 && pthread_join(thread, NULL) == 0);
    int error = mq_notify(queue, &event) == 0 ? 0 : errno;
#if !defined(__x86_64__) && !defined(__i386__)
    if (error == ENOSYS) return; // QEMU
#endif
    CHECK(error == 0);
    CHECK(setuid(getuid()) == 0);
    CHECK(mq_send(queue, "", 1, 0) == 0);
    sleep(10);
    CHECK(!"notified");
}

static volatile int alarms;

static void on_alarm(int signal) {
    alarms++;
}

// On 32-bit targets, `long` and most structs of the kernel are too short for these times.
static void test_times(void) {
    struct timeval value = {0, 1000};
    struct timespec time = {0, 1000000}, now;
    CHECK(select(0, NULL, NULL, NULL, &value) == 0);
    CHECK(pselect(0, NULL, NULL, NULL, &time, NULL) == 0 && time.tv_nsec == 1000000);
    CHECK(ppoll(NULL, 0, &time, NULL) == 0 && time.tv_nsec == 1000000);
    memset(&value, 0xff, sizeof(value));
    CHECK(gettimeofday(&value, NULL) == 0 && value.tv_usec >= 0 && value.tv_usec < 1000000);
    CHECK(thrd_sleep(&time, NULL) == 0);

    mtx_t mutex;
    cnd_t condition;
    CHECK(mtx_init(&mutex, mtx_timed) == thrd_success && cnd_init(&condition) == thrd_success);
    CHECK(mtx_lock(&mutex) == thrd_success && timespec_get(&now, TIME_UTC) == TIME_UTC);
    CHECK(mtx_timedlock(&mutex, &now) == thrd_timedout);
    CHECK(cnd_timedwait(&condition, &mutex, &now) == thrd_timedout);

    struct itimerval timer = {.it_value = {1000, 0}}, old_timer;
    CHECK(signal(SIGALRM, on_alarm) != SIG_ERR);
    CHECK(setitimer(ITIMER_REAL, &timer, NULL) == 0 && getitimer(ITIMER_REAL, &old_timer) == 0);
    CHECK(old_timer.it_value.tv_sec >= 990 && old_timer.it_value.tv_sec <= 1000);
    unsigned left = alarm(2000);
    CHECK(left >= 990 && left <= 1000);
    ualarm(1000, 0);
    for (int i = 0; i < 1000 && alarms == 0; i++) usleep(10000);
    CHECK(alarms == 1);

    struct itimerspec timer_value = {.it_value = {1000, 0}}, old_value;
    int fd = timerfd_create(CLOCK_MONOTONIC, 0);
    CHECK(fd >= 0 && timerfd_settime(fd, 0, &timer_value, NULL) == 0 && timerfd_gettime(fd, &old_value) == 0);
    CHECK(old_value.it_value.tv_sec >= 990 && old_value.it_value.tv_sec <= 1000 && close(fd) == 0);

    struct rusage usage;
    memset(&usage, 0xff, sizeof(usage));
    CHECK(getrusage(RUSAGE_SELF, &usage) == 0);
    CHECK(usage.ru_utime.tv_sec >= 0 && usage.ru_utime.tv_sec < 100 && usage.ru_utime.tv_usec < 1000000);
    CHECK(usage.ru_maxrss > 0 && usage.ru_maxrss < 1 << 30);

    struct shmid_ds info;
    int memory = shmget(IPC_PRIVATE, 4096, IPC_CREAT | 0600);
    CHECK(memory >= 0);
    int ok = shmctl(memory, IPC_STAT, &info) == 0 && info.shm_segsz == 4096 && info.shm_atime == 0 &&
        info.shm_ctime >= now.tv_sec - 10 && info.shm_ctime <= now.tv_sec + 1000;
    CHECK(shmctl(memory, IPC_RMID, NULL) == 0 && ok);
}

static int ends[2];

static void *wait_in_read(void *argument) {
    char byte;
    read(ends[0], &byte, 1);
    return NULL;
}

static void *wait_in_poll(void *argument) {
    poll(NULL, 0, -1);
    return NULL;
}

static void *wait_in_select(void *argument) {
    select(0, NULL, NULL, NULL, NULL);
    return NULL;
}

static void *wait_in_open(void *argument) {
    open(argument, O_RDONLY);
    return NULL;
}

// `pthread_cancel` ends a thread that waits in such a function.
static void test_cancellation(void) {
    char fifo[] = "/tmp/musl-functions-XXXXXX";
    CHECK(pipe(ends) == 0 && mkdtemp(fifo) != NULL && rmdir(fifo) == 0 && mkfifo(fifo, 0600) == 0);
    void *(*const waits[])(void *) = {wait_in_read, wait_in_poll, wait_in_select, wait_in_open};
    for (size_t i = 0; i < sizeof(waits) / sizeof(waits[0]); i++) {
        pthread_t thread;
        void *result;
        struct timespec end;
        CHECK(pthread_create(&thread, NULL, waits[i], fifo) == 0);
        usleep(10000);
        CHECK(pthread_cancel(thread) == 0 && clock_gettime(CLOCK_REALTIME, &end) == 0);
        end.tv_sec += 20;
        CHECK(pthread_timedjoin_np(thread, &result, &end) == 0 && result == PTHREAD_CANCELED);
    }
    CHECK(unlink(fifo) == 0 && close(ends[0]) == 0 && close(ends[1]) == 0);

    // The log needs its lock again, so this doesn't end the thread.
    CHECK(pthread_cancel(pthread_self()) == 0);
    openlog("test", LOG_NDELAY, LOG_USER);
    closelog();
    CHECK(pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, NULL) == 0);
}

static int directories, files;

static int visit(const char *path, const struct stat *info, int type, struct FTW *position) {
    directories += type == FTW_D && S_ISDIR(info->st_mode);
    files += type == FTW_F && S_ISREG(info->st_mode) && info->st_size == 5;
    return 0;
}

static void test_files(void) {
    CHECK(dup2(1000, 1000) == -1 && errno == EBADF && dup2(1, 1) == 1);

    char root[] = "/tmp/musl-functions-XXXXXX";
    CHECK(mkdtemp(root) != NULL && chdir(root) == 0);
    CHECK(mkdir("d", 0700) == 0);
    int fd = creat("d/f", 0600);
    CHECK(fd >= 0 && write(fd, "hello", 5) == 5 && close(fd) == 0);

    DIR *dir = opendir("d");
    CHECK(dir != NULL && closedir(dir) == 0);
    CHECK(opendir("d/f") == NULL && errno == ENOTDIR);

    _Alignas(struct dirent) char entries[1024];
    CHECK((fd = open("d", O_RDONLY | O_DIRECTORY)) >= 0);
    int length = getdents(fd, (struct dirent *)entries, sizeof(entries)), found = 0;
    for (int i = 0; i < length;) {
        const struct dirent *entry = (struct dirent *)(entries + i);
        CHECK(entry->d_reclen > 0);
        found += strcmp(entry->d_name, "f") == 0;
        i += entry->d_reclen;
    }
    CHECK(found == 1 && close(fd) == 0);
    CHECK((fd = open("d/f", O_RDWR)) >= 0);
    CHECK(fdopendir(fd) == NULL && errno == ENOTDIR);

    glob_t paths;
    CHECK(glob("*", GLOB_MARK, NULL, &paths) == 0);
    CHECK(paths.gl_pathc == 1 && strcmp(paths.gl_pathv[0], "d/") == 0);
    globfree(&paths);
    CHECK(setenv("HOME", "/home/me", 1) == 0);
    CHECK(glob("~", GLOB_TILDE_CHECK, NULL, &paths) == 0 && strcmp(paths.gl_pathv[0], "/home/me") == 0);
    globfree(&paths);

    CHECK(nftw(".", visit, 8, FTW_PHYS) == 0);
    CHECK(directories == 2 && files == 1);

    char *path = getcwd(NULL, 0);
    CHECK(path != NULL && strcmp(path, root) == 0);
    free(path);

    // The locks of a process don't affect itself.
    CHECK(lockf(fd, F_TLOCK, 0) == 0);
    pid_t pid = fork();
    if (pid == 0) _exit(lockf(fd, F_TEST, 0) == -1 && errno == EACCES ? 0 : 1);
    CHECK(wait_for(pid) == 0);

    CHECK(fcntl(fd, F_SETFL, O_APPEND) == 0 && (fcntl(fd, F_GETFL) & (O_APPEND | O_DIRECT)) == O_APPEND);
    CHECK(ftruncate(fd, 3LL << 30) == 0);
    CHECK(sync_file_range(fd, 5LL << 30, 4096, SYNC_FILE_RANGE_WRITE) == 0 && readahead(fd, 2LL << 30, 4096) == 0);

    struct stat info;
    struct timeval times[2] = {{3000000000, 0}, {3000000000, 0}};
    CHECK(futimes(fd, times) == 0 && fstat(fd, &info) == 0 && info.st_mtime == 3000000000);
    times[1].tv_sec++;
    CHECK(futimesat(AT_FDCWD, "d/f", times) == 0 && fstat(fd, &info) == 0 && info.st_mtime == 3000000001);
    times[1].tv_sec++;
    CHECK(lutimes("d/f", times) == 0 && fstat(fd, &info) == 0 && info.st_mtime == 3000000002);
    times[1].tv_sec++;
    CHECK(utimes("d/f", times) == 0 && fstat(fd, &info) == 0 && info.st_mtime == 3000000003);

    char letters[] = "abc";
    struct iovec vector = {letters, 3};
    CHECK(fcntl(fd, F_SETFL, 0) == 0 && pwritev2(fd, &vector, 1, 5LL << 30, 0) == 3);
    memset(letters, 0, sizeof(letters));
    CHECK(pread(fd, letters, 3, 5LL << 30) == 3 && strcmp(letters, "abc") == 0);
    memset(letters, 0, sizeof(letters));
    CHECK(preadv2(fd, &vector, 1, 5LL << 30, 0) == 3 && strcmp(letters, "abc") == 0);
    CHECK(mmap(NULL, 1, PROT_READ, MAP_SHARED, fd, 1) == MAP_FAILED && errno == EINVAL);
    if (sizeof(long) == 4) CHECK(mmap(NULL, 1, PROT_READ, MAP_SHARED, fd, 1LL << 62) == MAP_FAILED && errno == EINVAL);

    struct statvfs file_system;
    CHECK(statvfs("d/f", &file_system) == 0 && file_system.f_bsize >= 512 && file_system.f_bsize <= 1 << 24);
    CHECK(file_system.f_blocks >= file_system.f_bfree && file_system.f_namemax > 0 && file_system.f_namemax <= 4096);
    CHECK(close(fd) == 0);
    CHECK((fd = open("d/f", O_RDONLY)) >= 0 && close(fd) == 0);

    CHECK(unlink("d/f") == 0 && rmdir("d") == 0 && chdir("/") == 0 && rmdir(root) == 0);
}

int main(void) {
    test_terminal();
    test_patterns();
    test_processes();
    test_queued_signal();
    test_printf();
    test_times();
    test_files();
    CHECK(fork_and_wait(test_cancellation) == 42 << 8);
    test_notification();
    return 0;
}
