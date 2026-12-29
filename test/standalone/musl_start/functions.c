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
#include <pthread.h>
#include <pty.h>
#include <regex.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/sem.h>
#include <sys/stat.h>
#include <sys/wait.h>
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

    CHECK(sysconf(_SC_MINSIGSTKSZ) >= MINSIGSTKSZ);
    long page_size = getauxval(AT_PAGESZ);
    CHECK(sysconf(_SC_PAGESIZE) == page_size && getpagesize() == page_size);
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

static int directories, files;

static int visit(const char *path, const struct stat *info, int type, struct FTW *position) {
    directories += type == FTW_D && S_ISDIR(info->st_mode);
    files += type == FTW_F && S_ISREG(info->st_mode) && info->st_size == 5;
    return 0;
}

static void test_files(void) {
    char root[] = "/tmp/musl-functions-XXXXXX";
    CHECK(mkdtemp(root) != NULL && chdir(root) == 0);
    CHECK(mkdir("d", 0700) == 0);
    int fd = creat("d/f", 0600);
    CHECK(fd >= 0 && write(fd, "hello", 5) == 5 && close(fd) == 0);

    DIR *dir = opendir("d");
    CHECK(dir != NULL && closedir(dir) == 0);
    CHECK(opendir("d/f") == NULL && errno == ENOTDIR);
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
    CHECK(ftruncate(fd, 3LL << 30) == 0 && close(fd) == 0);
    CHECK((fd = open("d/f", O_RDONLY)) >= 0 && close(fd) == 0);

    CHECK(unlink("d/f") == 0 && rmdir("d") == 0 && chdir("/") == 0 && rmdir(root) == 0);
}

int main(void) {
    test_terminal();
    test_patterns();
    test_processes();
    test_files();
    test_notification();
    return 0;
}
