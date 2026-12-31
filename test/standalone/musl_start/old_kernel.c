// With old kernels, functions of musl use older syscalls. A filter for syscalls lets a new kernel behave
// like an old one.
#define _GNU_SOURCE
#include <aio.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/filter.h>
#include <linux/futex.h>
#include <linux/seccomp.h>
#include <pthread.h>
#include <pty.h>
#include <sched.h>
#include <stddef.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/inotify.h>
#include <sys/ipc.h>
#include <sys/membarrier.h>
#include <sys/msg.h>
#include <sys/prctl.h>
#include <sys/ptrace.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/sem.h>
#include <sys/shm.h>
#include <sys/signalfd.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/timex.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            fprintf(stderr, "%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            exit(1); \
        } \
    } while (0)

// The last syscalls of these versions, `timerfd_gettime` and `inotify_rm_watch`. Later ones have larger
// numbers.
#ifdef __x86_64__
#define LINUX_2_6_26 287
#define LINUX_2_6_15 255
#else
#define LINUX_2_6_26 326
#define LINUX_2_6_15 293
#endif

static void add_filter(struct sock_filter *filter, int length) {
    struct sock_fprog program = {length, filter};
    CHECK(prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0 && prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program) == 0);
}

static void forget_syscalls_after(int last) {
    struct sock_filter filter[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JGT | BPF_K, last, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    add_filter(filter, sizeof(filter) / sizeof(filter[0]));
    struct statx info;
    CHECK(syscall(SYS_statx, AT_FDCWD, "/", 0, STATX_BASIC_STATS, &info) == -1 && errno == ENOSYS);
}

// Private futexes are new in Linux 2.6.22. `fchdir` and `fchown` accept `O_PATH` since Linux 3.5 and never.
static void reject_newer_arguments(void) {
#ifdef SYS_fchown32
    int fchown_number = SYS_fchown32;
#else
    int fchown_number = SYS_fchown;
#endif
    struct sock_filter filter[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_fchdir, 5, 0),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, fchown_number, 4, 0),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_futex, 0, 4),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[1])),
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, FUTEX_PRIVATE_FLAG, 0, 2),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EBADF),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    add_filter(filter, sizeof(filter) / sizeof(filter[0]));
}

static void test_files(void) {
    char root[] = "/tmp/musl-old-kernel-XXXXXX";
    CHECK(mkdtemp(root) != NULL && chdir(root) == 0);
    int fd = open("f", O_CREAT | O_RDWR, 0600);
    CHECK(fd >= 0 && write(fd, "hello", 5) == 5 && symlink("f", "l") == 0);

    struct stat info, link_info;
    CHECK(stat("l", &info) == 0 && S_ISREG(info.st_mode) && info.st_size == 5 && info.st_mtime > 1600000000);
    CHECK(fstat(fd, &link_info) == 0 && link_info.st_ino == info.st_ino && link_info.st_dev == info.st_dev);
    CHECK(lstat("l", &link_info) == 0 && S_ISLNK(link_info.st_mode));
    CHECK(stat("none", &info) == -1 && errno == ENOENT);
    struct statx extended;
    CHECK(statx(AT_FDCWD, "f", 0, STATX_BASIC_STATS, &extended) == 0 && extended.stx_size == 5);
    CHECK(ftok("f", 1) != -1 && ftok("none", 1) == -1 && errno == ENOENT);

    CHECK(faccessat(AT_FDCWD, "f", R_OK, AT_EACCESS) == 0 && euidaccess("none", F_OK) == -1 && errno == ENOENT);
    CHECK(fchmodat(AT_FDCWD, "f", 0640, AT_SYMLINK_NOFOLLOW) == 0 && stat("f", &info) == 0);
    CHECK((info.st_mode & 0777) == 0640);
    CHECK(rename("f", "g") == 0 && access("g", F_OK) == 0 && access("f", F_OK) == -1);
    char name[] = "XXXXXX";
    CHECK(strcmp(mktemp(name), "") != 0);

    int terminal, program;
    CHECK(openpty(&terminal, &program, NULL, NULL, NULL) == 0 && ttyname(program) != NULL);

    CHECK(dup3(fd, 100, O_CLOEXEC) == 100 && fcntl(100, F_GETFD) == FD_CLOEXEC);
    CHECK(dup3(fd, fd, 0) == -1 && errno == EINVAL);
    int ends[2];
    CHECK(pipe2(ends, O_CLOEXEC) == 0 && fcntl(ends[1], F_GETFD) == FD_CLOEXEC);
    CHECK(unlink("g") == 0 && unlink("l") == 0 && chdir("/") == 0 && rmdir(root) == 0);
}

// Linux 2.6.15 has no `openat`, `mkdirat`, `unlinkat`, `fchmodat`, `mknodat` and `pselect6`.
static void test_without_at(void) {
    char root[] = "/tmp/musl-old-kernel-XXXXXX", missing[] = "/none/XXXXXX";
    CHECK(mkdtemp(root) != NULL && chdir(root) == 0);
    CHECK(mkdtemp(missing) == NULL && errno == ENOENT);
    CHECK(mkdir("d", 0700) == 0 && chmod("d", 0500) == 0 && mkfifo("p", 0600) == 0);
    struct stat info;
    CHECK(stat("d", &info) == 0 && S_ISDIR(info.st_mode) && (info.st_mode & 0777) == 0500);
    CHECK(lstat("p", &info) == 0 && S_ISFIFO(info.st_mode));
    int fd = open("p", O_RDWR | O_CLOEXEC);
    CHECK(fd >= 0 && fcntl(fd, F_GETFD) == FD_CLOEXEC);

    fd_set readable;
    FD_ZERO(&readable);
    FD_SET(fd, &readable);
    struct timeval time = {0, 1000};
    CHECK(select(fd + 1, &readable, NULL, NULL, &time) == 0);
    CHECK(remove("p") == 0 && remove("d") == 0 && chdir("/") == 0 && rmdir(root) == 0);
}

static void test_events(void) {
    int events = epoll_create1(0), counter = eventfd(3, 0);
    CHECK(events >= 0 && counter >= 0);
    struct epoll_event event = {EPOLLIN, {.fd = counter}};
    CHECK(epoll_ctl(events, EPOLL_CTL_ADD, counter, &event) == 0);
    memset(&event, 0, sizeof(event));
    CHECK(epoll_wait(events, &event, 1, 1000) == 1 && event.data.fd == counter);
    CHECK(inotify_init() >= 0);
    sigset_t signals;
    sigemptyset(&signals);
    int fd = signalfd(-1, &signals, SFD_CLOEXEC);
    CHECK(fd >= 0 && fcntl(fd, F_GETFD) == FD_CLOEXEC);
}

static void *read_byte(void *fd) {
    char byte;
    return (void *)read(*(int *)fd, &byte, 1);
}

static void test_processes(void) {
    struct rlimit limit;
    CHECK(getrlimit(RLIMIT_NOFILE, &limit) == 0 && limit.rlim_cur > 100);
    limit.rlim_cur = 150;
    CHECK(setrlimit(RLIMIT_NOFILE, &limit) == 0 && sysconf(_SC_OPEN_MAX) == 150);
    struct timex clock = {0};
    CHECK(sched_getcpu() >= 0 && adjtimex(&clock) >= 0 && clock.tick > 0);

    // The replacement for `membarrier` interrupts the other threads.
    int ends[2];
    pthread_t thread;
    void *result;
    CHECK(pipe(ends) == 0 && pthread_create(&thread, NULL, read_byte, &ends[0]) == 0);
    CHECK(membarrier(MEMBARRIER_CMD_PRIVATE_EXPEDITED, 0) == 0);
    CHECK(write(ends[1], "", 1) == 1 && pthread_join(thread, &result) == 0 && result == (void *)1);

    pid_t pid;
    int status;
    char *arguments[] = {"sh", "-c", "exit 3", NULL};
    CHECK(posix_spawn(&pid, "/bin/sh", NULL, NULL, arguments, NULL) == 0);
    CHECK(waitpid(pid, &status, 0) == pid && status == 3 << 8);
}

// On x86, all of these functions use the syscall `ipc`.
static void test_ipc(void) {
    int memory = shmget(IPC_PRIVATE, 4096, 0600);
    CHECK(memory >= 0);
    int *address = shmat(memory, NULL, 0);
    struct shmid_ds memory_info;
    int ok = address != (void *)-1 && (*address = 5) && shmctl(memory, IPC_STAT, &memory_info) == 0 &&
        memory_info.shm_segsz == 4096 && memory_info.shm_nattch == 1 && shmdt(address) == 0;
    CHECK(shmctl(memory, IPC_RMID, NULL) == 0 && ok);

    int semaphores = semget(IPC_PRIVATE, 2, 0600);
    CHECK(semaphores >= 0);
    struct sembuf add = {0, 2, 0}, wait = {1, -1, 0};
    struct timespec time = {0, 1000000};
    union { int val; } value = {7};
    ok = semop(semaphores, &add, 1) == 0 && semctl(semaphores, 0, GETVAL) == 2 &&
        semtimedop(semaphores, &wait, 1, &time) == -1 && errno == EAGAIN &&
        semctl(semaphores, 1, SETVAL, value) == 0 && semctl(semaphores, 1, GETVAL) == 7;
    CHECK(semctl(semaphores, 0, IPC_RMID) == 0 && ok);

    int queue = msgget(IPC_PRIVATE, 0600);
    CHECK(queue >= 0);
    struct { long type; char text[4]; } message = {5, "abc"}, received = {0};
    ok = msgsnd(queue, &message, 4, 0) == 0 && msgrcv(queue, &received, 4, 5, 0) == 4 && received.type == 5 &&
        strcmp(received.text, "abc") == 0 && msgrcv(queue, &received, 4, 0, IPC_NOWAIT) == -1 && errno == ENOMSG;
    CHECK(msgctl(queue, IPC_RMID, NULL) == 0 && ok);
}

static pthread_once_t once = PTHREAD_ONCE_INIT;
static int ends[2];

static void initialize_slowly(void) {
    usleep(50000);
}

static void *call_once(void *argument) {
    pthread_once(&once, initialize_slowly);
    usleep(50000);
    return write(ends[1], "", 1) == 1 ? NULL : argument;
}

static void test_newer_arguments(void) {
    char root[] = "/tmp/musl-old-kernel-XXXXXX";
    CHECK(mkdtemp(root) != NULL);
    int fd = open(root, O_PATH | O_DIRECTORY);
    CHECK(fd >= 0 && fchown(fd, -1, -1) == 0 && fchdir(fd) == 0 && rmdir(root) == 0 && chdir("/") == 0);
    CHECK(fchdir(1000) == -1 && errno == EBADF);

    // Each thread waits for the other one.
    pthread_t thread;
    char byte;
    struct aiocb request = {.aio_buf = &byte, .aio_nbytes = 1, .aio_sigevent.sigev_notify = SIGEV_NONE};
    const struct aiocb *requests[] = {&request};
    CHECK(pipe(ends) == 0 && pthread_create(&thread, NULL, call_once, &once) == 0);
    usleep(10000);
    CHECK(pthread_once(&once, initialize_slowly) == 0);
    request.aio_fildes = ends[0];
    CHECK(aio_read(&request) == 0 && aio_suspend(requests, 1, NULL) == 0 && aio_return(&request) == 1);
    void *result;
    CHECK(pthread_join(thread, &result) == 0 && result == NULL);
}

#ifdef __i386__
// Old kernels, and some emulators and debuggers, don't tell the program where the vDSO is. musl uses it for syscalls.
static void test_without_vdso(void) {
    pid_t pid = fork();
    if (pid == 0) {
        CHECK(ptrace(PTRACE_TRACEME, 0, NULL, NULL) == 0);
        execle("/proc/self/exe", "program", NULL, (char *[]){"WITHOUT_VDSO=1", NULL});
        _exit(1);
    }
    int status;
    struct user_regs_struct registers;
    CHECK(waitpid(pid, &status, 0) == pid && WIFSTOPPED(status));
    CHECK(ptrace(PTRACE_GETREGS, pid, NULL, &registers) == 0);
    // The arguments, the environment and the auxiliary vector follow each other, with a zero after each.
    long *address = (long *)registers.esp + 1;
    for (int zeros = 0; zeros < 2;) zeros += ptrace(PTRACE_PEEKDATA, pid, address++, NULL) == 0;
    for (long type; (type = ptrace(PTRACE_PEEKDATA, pid, address, NULL)) != AT_NULL; address += 2) {
        if (type != AT_SYSINFO && type != AT_SYSINFO_EHDR) continue;
        CHECK(ptrace(PTRACE_POKEDATA, pid, address, AT_IGNORE) == 0);
    }
    CHECK(ptrace(PTRACE_DETACH, pid, NULL, NULL) == 0);
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
}
#endif

int main(void) {
    alarm(60);
#ifdef __i386__
    if (getenv("WITHOUT_VDSO")) return !!getauxval(AT_SYSINFO);
    test_without_vdso();
#endif
    forget_syscalls_after(LINUX_2_6_26);
    test_files();
    test_events();
    test_processes();
    test_ipc();

    forget_syscalls_after(LINUX_2_6_15);
    test_without_at();
    reject_newer_arguments();
    test_newer_arguments();
    return 0;
}
