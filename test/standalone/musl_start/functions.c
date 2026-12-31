// Functions of musl that wazig has in Zig, and that were wrong on some targets or on all.
#define _GNU_SOURCE
#include <complex.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fenv.h>
#include <float.h>
#include <fnmatch.h>
#include <ftw.h>
#include <glob.h>
#include <locale.h>
#include <math.h>
#include <mqueue.h>
#include <poll.h>
#include <pthread.h>
#include <pty.h>
#include <regex.h>
#include <sched.h>
#include <signal.h>
#include <stdbool.h>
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

static bool is_terminal_broken;

static void break_terminal(void) {
    if (!is_terminal_broken) return;
    usleep(20000);
    for (int fd = 3; fd < 32; fd++) {
        if (isatty(fd) && ptsname(fd) == NULL) close(fd);
    }
}

static void do_nothing(int signal) {}

// It waits until the new process has its terminal, or can't have it. A signal must not end that.
static void test_new_process_with_terminal(void) {
    struct sigaction action = {.sa_handler = do_nothing}, old_action;
    struct itimerval often = {{0, 1000}, {0, 1000}}, never = {0};
    sigset_t mask;
    int terminal;
    CHECK(pthread_atfork(NULL, NULL, break_terminal) == 0 && sigaction(SIGALRM, &action, &old_action) == 0);
    CHECK(setitimer(ITIMER_REAL, &often, NULL) == 0);
    is_terminal_broken = true;
    CHECK(forkpty(&terminal, NULL, NULL, NULL) == -1 && errno == EBADF);
    is_terminal_broken = false;
    CHECK(setitimer(ITIMER_REAL, &never, NULL) == 0 && sigaction(SIGALRM, &old_action, NULL) == 0);

    pid_t pid = forkpty(&terminal, NULL, NULL, NULL);
    bool is_mask_empty = sigprocmask(SIG_SETMASK, NULL, &mask) == 0 && sigisemptyset(&mask);
    if (pid == 0) _exit(is_mask_empty && isatty(0) && tcgetpgrp(0) == getpid() ? 0 : 1);
    CHECK(wait_for(pid) == 0 && is_mask_empty && close(terminal) == 0);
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
    snprintf(text, sizeof(text), "%.2f %.2Lf %d %g", 1.25, 2.5L, 3, 4.5);
    CHECK(strcmp(text, "1.25 2.50 3 4.5") == 0);
}

// The compiler doesn't know the result.
static double number(double value) {
    volatile double result = value;
    return result;
}

static long double wide(long double value) {
    volatile long double result = value;
    return result;
}

#define CHECK_NEAR(value, expected, epsilon) CHECK(fabsl((value) - (expected)) <= 32 * (epsilon) * fabsl(expected))

static void test_math(void) {
    CHECK_NEAR(expl(wide(0.75)), 2.117000016612674668545369819837095610134L, LDBL_EPSILON);
    CHECK_NEAR(expl(wide(-40.5)), 2.57675710915498094812440394748645151336e-18L, LDBL_EPSILON);
    CHECK_NEAR(exp2l(wide(0.75)), 1.68179283050742908606225095246642979008L, LDBL_EPSILON);
    CHECK_NEAR(expm1l(wide(0.75)), 1.117000016612674668545369819837095610134L, LDBL_EPSILON);
    CHECK_NEAR(expm1l(wide(700)), 1.014232054735004509455329595231267615205e+304L, LDBL_EPSILON);
#if LDBL_MAX_EXP == 16384
    CHECK_NEAR(expm1l(wide(11356.5)), 1.162207662070283274314222369026804075663e+4932L, LDBL_EPSILON);
    CHECK_NEAR(sinhl(wide(11357)), 9.580782467129712829928367409421550497707e+4931L, LDBL_EPSILON);
#endif
    CHECK_NEAR(expm1l(wide(0x1p-40)), 9.094947017733418282213157017234997920852e-13L, LDBL_EPSILON);
    CHECK_NEAR(logl(wide(0.75)), -0.2876820724517809274392190059938274315035L, LDBL_EPSILON);
    CHECK_NEAR(log2l(wide(0.75)), -0.4150374992788438185462610560521834912402L, LDBL_EPSILON);
    CHECK_NEAR(log10l(wide(0.75)), -0.1249387366082999531324498861938707443363L, LDBL_EPSILON);
    CHECK_NEAR(log1pl(wide(0.75)), 0.5596157879354226862708885005268265934861L, LDBL_EPSILON);
    CHECK_NEAR(log1pl(wide(0x1p-40)), 9.094947017725146476087627994346924709042e-13L, LDBL_EPSILON);
    CHECK_NEAR(sinhl(wide(0.75)), 0.8223167319358299807036616344469138485821L, LDBL_EPSILON);
    CHECK_NEAR(sinhl(wide(30.5)), 8.809508975677815706080492352087541457136e+12L, LDBL_EPSILON);
    CHECK_NEAR(sinhl(wide(700)), 5.071160273675022547276647976156338076023e+303L, LDBL_EPSILON);
    CHECK_NEAR(sinhl(wide(0x1p-40)), 9.094947017729282379150391878860640877107e-13L, LDBL_EPSILON);
    CHECK_NEAR(coshl(wide(0.5)), 1.127625965206380785226225161402672012548L, LDBL_EPSILON);
    CHECK_NEAR(coshl(wide(30.5)), 8.809508975677815706080492408844393783463e+12L, LDBL_EPSILON);
    CHECK_NEAR(tanhl(wide(0.25)), 0.2449186624037091292778011314910169575066L, LDBL_EPSILON);
    CHECK_NEAR(tanhl(wide(0.75)), 0.6351489523872873192144343573124964950925L, LDBL_EPSILON);
    CHECK_NEAR(asinhl(wide(0.75)), 0.6931471805599453094172321214581765680755L, LDBL_EPSILON);
    CHECK_NEAR(asinhl(wide(30.5)), 4.111142500863215824918025579618188520293L, LDBL_EPSILON);
    CHECK_NEAR(acoshl(wide(1.25)), 0.6931471805599453094172321214581765680755L, LDBL_EPSILON);
    CHECK_NEAR(acoshl(wide(30.5)), 4.110605010811753147295121616363358802947L, LDBL_EPSILON);
    CHECK_NEAR(atanhl(wide(0.25)), 0.2554128118829953416027570481518309674391L, LDBL_EPSILON);
    CHECK_NEAR(atanhl(wide(0.75)), 0.9729550745276566525526763717215898648185L, LDBL_EPSILON);

    // The logarithms of powers are exact.
    for (int i = LDBL_MIN_EXP; i < LDBL_MAX_EXP; i++) CHECK(log2l(ldexpl(1, i)) == i);
    long double power = 1;
    for (int i = 0; i < (LDBL_MANT_DIG == 53 ? 23 : 28); i++, power *= 10) CHECK(log10l(power) == i);

    CHECK_NEAR(powl(wide(1.5), 2.25L), 2.490034319325723582919778115240746209246L, LDBL_EPSILON);
    CHECK_NEAR(exp10l(wide(0.75)), 5.623413251903490803949510397764812314683L, LDBL_EPSILON);
    CHECK_NEAR(erfl(wide(0.5)), 0.5204998778130465376827466538919645287365L, LDBL_EPSILON);
    CHECK_NEAR(erfl(wide(1.5)), 0.9661051464753107270669762616459478586814L, LDBL_EPSILON);
    CHECK_NEAR(erfcl(wide(1)), 0.1572992070502851306587793649173907407039L, LDBL_EPSILON);
    CHECK_NEAR(erfcl(wide(3.5)), 7.430983723414127455236837560956357206601e-7L, LDBL_EPSILON);
    CHECK_NEAR(lgammal(wide(1 + 0x1p-40L)), -5.249745890076017814837817174241475433141e-13L, LDBL_EPSILON);
    CHECK_NEAR(lgammal(wide(30.5)), 72.95347118416940832383855304384388538376L, LDBL_EPSILON);
    CHECK_NEAR(lgammal(wide(-0.5)), 1.265512123484645396488945797134705923899L, LDBL_EPSILON);
    CHECK(signgam == -1);
    CHECK_NEAR(tgammal(wide(5.5)), 52.34277778455352018114900849241819367949L, LDBL_EPSILON);
    CHECK_NEAR(tgammal(wide(-20.5)), -2.834656574391334871400423280259611986468e-19L, LDBL_EPSILON);
#if LDBL_MANT_DIG == 113 // With 80 bits, `powl` of musl is less exact for large results.
    CHECK_NEAR(powl(wide(0.75), -30000), 1.452440161138602666413899771990172985668e+3748L, LDBL_EPSILON);
    CHECK_NEAR(exp10l(wide(-4000.5)), 3.16227766016837933199889354443271853372e-4001L, LDBL_EPSILON);
    CHECK_NEAR(erfcl(wide(100)), 6.405961424921732039021339148586394148214e-4346L, LDBL_EPSILON);
    CHECK_NEAR(tgammal(wide(1500.5)), 1.242348955202808989953875867714538747368e+4113L, LDBL_EPSILON);
#endif
#if LDBL_MAX_EXP == 16384
    // Subnormal numbers.
    CHECK(erfl(wide(0x1p-16440L)) > 0x1p-16440L);
    CHECK_NEAR(lgammal(wide(0x1p-16440L)), 11395.33964840550088681929607677242277916L, LDBL_EPSILON);
    CHECK(tgammal(wide(0x1p-16383L)) == 0x1p+16383L);
    CHECK(expl(wide(-16384)) == 0 && expl(wide(-16445.5)) == 0);
#endif
    CHECK_NEAR(pow(number(1.1), 500), 4.9698419673124675375e+20, DBL_EPSILON);
    CHECK_NEAR(pow(number(0.9999999), 1e9), 3.7200575714936368288e-44, DBL_EPSILON);
    CHECK_NEAR(acosh(number(1.5)), 0.962423650119206895, DBL_EPSILON);
    CHECK_NEAR(tgamma(number(5.5)), 52.342777784553520181, DBL_EPSILON);
    CHECK_NEAR(jn(3, number(0.5)), 0.0025637299945872440754, DBL_EPSILON);
    CHECK_NEAR(jn(5, number(20)), 0.15116976798239497461, DBL_EPSILON);
    CHECK_NEAR(yn(2, number(3)), -0.16040039348492372968, DBL_EPSILON);
    CHECK_NEAR(coshf(number(1.5)), 2.352409615, FLT_EPSILON);
    CHECK_NEAR(coshf(number(50)), 2.592352764e+21, FLT_EPSILON);
    CHECK_NEAR(j1f(number(20)), 0.06683312418, FLT_EPSILON);
    CHECK_NEAR(y1f(number(20)), -0.1655116144, FLT_EPSILON);

    double complex z = 1 + 0.5 * I;
    double complex exp_z = cexp(z), log_z = clogf(z), sqrt_z = csqrtl(z);
    CHECK_NEAR(creal(exp_z), 2.38551673095913557603694115075693165603, DBL_EPSILON);
    CHECK_NEAR(cimag(exp_z), 1.303213729686995509272256581361882068175, DBL_EPSILON);
    CHECK_NEAR(creal(log_z), 0.1115717756571048778831475451549172516873, FLT_EPSILON);
    CHECK_NEAR(cimag(log_z), 0.4636476090008061162142562314612144020285, FLT_EPSILON);
    CHECK_NEAR(creal(sqrt_z), 1.029085513635746125160990523790225210619, DBL_EPSILON);
    CHECK_NEAR(cimag(sqrt_z), 0.2429341358783228390914319379472662810962, DBL_EPSILON);
    CHECK(cabsl(3 + 4 * I) == 5);

    int quotient;
    CHECK(remquol(wide(0x1p50L + 1), 3, &quotient) == -1 && (quotient & 7) == 6);
    CHECK(remainderl(wide(0x1p50L + 1), 3) == -1);

#ifndef SOFT_FLOAT // compiler_rt has no exceptions and only one rounding mode.
    feclearexcept(FE_ALL_EXCEPT);
    CHECK(coshf(number(1e-10)) == 1 && !fetestexcept(FE_OVERFLOW));
    CHECK(atanhl(wide(1)) == INFINITY && fetestexcept(FE_DIVBYZERO));
    CHECK(exp2l(wide(LDBL_MAX_EXP)) == INFINITY && fetestexcept(FE_OVERFLOW));
#ifndef __mips__ // Clang computes `-1 / 0.0` in musl's code at compile time.
    feclearexcept(FE_ALL_EXCEPT);
    CHECK(y1(number(0)) == -INFINITY && fetestexcept(FE_DIVBYZERO));
#endif
    // These also end if every addition changes the sum.
    CHECK(fesetround(FE_UPWARD) == 0);
    CHECK_NEAR(expm1l(wide(0.25)), 0.2840254166877414840734205680624364583362L, LDBL_EPSILON);
    CHECK(fesetround(FE_TONEAREST) == 0);
#endif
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

static void test_texts(void) {
    CHECK(strcmp(strerror(0), "No error information") == 0);
    CHECK(strcmp(strerror(EHOSTDOWN), "Host is down") == 0);
    CHECK(strcmp(strerror(EBADFD), "File descriptor in bad state") == 0);

    const struct { int year; const char *text; } years[] = {{-999, "-999\n"}, {-1, "-1\n"}, {0, "0\n"}, {42, "42\n"}, {999, "999\n"}, {1000, "1000\n"}, {9999, "9999\n"}};
    for (int i = 0; i < 7; i++) {
        struct tm time = {.tm_year = years[i].year - 1900, .tm_mday = 1};
        char *text = asctime(&time);
        CHECK(memcmp(text, "Sun Jan  1 00:00:00 ", 20) == 0 && strcmp(text + 20, years[i].text) == 0);
    }

    // musl ignores names of time zones that are not its own.
    char name[] = "XYZ", text[8];
    struct tm time = {.tm_zone = name};
    CHECK(strftime(text, sizeof(text), "[%Z]", &time) == 2 && strcmp(text, "[]") == 0);
}

#ifdef SOFT_FLOAT
bool variadic_cpp(void);
#endif

int main(void) {
#ifdef SOFT_FLOAT
    CHECK(variadic_cpp());
#endif
    test_terminal();
    test_new_process_with_terminal();
    test_patterns();
    test_processes();
    test_queued_signal();
    test_printf();
    test_math();
    test_times();
    test_files();
    test_texts();
    CHECK(fork_and_wait(test_cancellation) == 42 << 8);
    test_notification();
    return 0;
}
