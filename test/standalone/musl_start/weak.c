// musl's C files define some functions and variables only for programs that don't need the real ones: weak functions
// that do nothing, and weak zeros. The real ones, which wazig has in Zig, have to win.

#define _GNU_SOURCE
#include <errno.h>
#include <libintl.h>
#include <locale.h>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int is_filled(const unsigned char *bytes, size_t size) {
    for (size_t i = 0; i < size; i++) if (bytes[i] != 0xaa) return 0;
    return 1;
}

// `fclose` removes the stream from the list of streams that the thread has locked.
static int close_locked_stream(void) {
    enum { count = 32, step = 16, size = 1024 };
    unsigned char *memory[count];
    FILE *stream = fopen("/dev/null", "r"), *other = fopen("/dev/null", "r");
    if (!stream || !other) return 0;
    flockfile(stream);
    if (fclose(stream)) return 0;
    // One of these has the memory of the stream. That is a `FILE` and its buffer, which are a bit larger.
    for (int i = 0; i < count; i++) {
        if (!(memory[i] = malloc(size + i * step))) return 0;
        memset(memory[i], 0xaa, size);
    }
    flockfile(other);
    for (int i = 0; i < count; i++) if (!is_filled(memory[i], size)) return 0;
    return 1;
}

static int locked_by;
static FILE *locked_stream;

static void *lock_stream(void *arg) {
    locked_by = gettid();
    flockfile(locked_stream);
    return arg;
}

// Another thread can get the same number. It must not have the lock of the thread that ended.
static int end_thread_with_locked_stream(void) {
    pthread_t thread;
    locked_stream = fopen("/dev/null", "r");
    if (!locked_stream || pthread_create(&thread, NULL, lock_stream, NULL) || pthread_join(thread, NULL)) return 0;
    const int *fields = (const int *)locked_stream;
    for (int i = 0; i < 64; i++) if (fields[i] == locked_by) return 0;
    return 1;
}

static void handle_signal(int signal) {}

static int interrupt_wait(void) {
    pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
    pthread_cond_t condition = PTHREAD_COND_INITIALIZER;
    struct sigaction action = { .sa_handler = handle_signal };
    struct timespec end;
    sem_t semaphore;
    if (clock_gettime(CLOCK_REALTIME, &end) || pthread_mutex_lock(&mutex)) return 0;
    if (pthread_cond_timedwait(&condition, &mutex, &end) != ETIMEDOUT) return 0;

    if (sem_init(&semaphore, 0, 0) || sigaction(SIGALRM, &action, NULL)) return 0;
    ualarm(20000, 20000);
    end.tv_sec += 5;
    int interrupted = sem_timedwait(&semaphore, &end) == -1 && errno == EINTR;
    ualarm(0, 0);
    return interrupted;
}

static int set_locale(void) {
    return setlocale(LC_ALL, "C") != NULL;
}

static int set_text_domain(void) {
    return bindtextdomain("name", "/") != NULL;
}

static int take_random_number(void) {
    return random() >= 0;
}

static volatile int stop;

static void *call_often(void *function) {
    while (!stop) if (!((int (*)(void))function)()) return function;
    return NULL;
}

// While another thread has the lock of such a function, `fork` waits. Else the new process would wait forever.
static int fork_while_locked(int (*function)(void)) {
    pthread_t thread;
    void *result;
    int status = 0;
    stop = 0;
    if (pthread_create(&thread, NULL, call_often, (void *)function)) return 0;
    for (int i = 0; i < 500 && status == 0; i++) {
        pid_t pid = fork();
        if (pid == 0) {
            signal(SIGALRM, SIG_DFL);
            alarm(10);
            _exit(!function());
        }
        if (waitpid(pid, &status, 0) != pid) return 0;
    }
    stop = 1;
    return !pthread_join(thread, &result) && !result && status == 0;
}

int main(void) {
    int result = 0;
    if (!close_locked_stream()) result = 1;
    else if (!end_thread_with_locked_stream()) result = 2;
    else if (!interrupt_wait()) result = 3;
    else if (!fork_while_locked(set_locale)) result = 4;
    else if (!fork_while_locked(set_text_domain)) result = 5;
    else if (!fork_while_locked(take_random_number)) result = 6;
    // `exit` would wait for the stream of the thread that ended.
    _exit(result);
}
