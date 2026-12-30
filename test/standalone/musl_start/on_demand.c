// Some parts of the libc are only for programs that use them: `exit` then writes what is still in the buffers
// of the streams, a system call can end the thread, and `fclose` cancels `aio`. Each check runs in a new
// process, which didn't use such a part before.

#define _GNU_SOURCE
#include <aio.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int file;
static int empty_pipe[2];

static int run(int (*function)(void)) {
    pid_t pid = fork();
    if (pid == 0) exit(function());

    int status, result, waits = 2000;
    while (!(result = waitpid(pid, &status, WNOHANG))) {
        if (!waits--) kill(pid, SIGKILL);
        usleep(10000);
    }
    return pid > 0 && result == pid && WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static int file_is(const char *expected) {
    char text[32] = { 0 };
    ssize_t len = pread(file, text, sizeof(text), 0);
    int result = len == (ssize_t)strlen(expected) && !memcmp(text, expected, len);
    return result && !ftruncate(file, 0) && !lseek(file, 0, SEEK_SET);
}

static int write_stream(void) {
    FILE *stream = fdopen(file, "w");
    return !stream || fputs("abc", stream) < 0;
}

static int write_stream_in_last_thread(void) {
    if (write_stream()) return 1;
    pthread_exit(NULL);
}

static void print_more(void) {
    printf("second");
}

static int write_stdout(void) {
    if (dup2(file, 1) != 1 || atexit(print_more)) return 1;
    return printf("%s ", "first") != 6;
}

static int read_stream(void) {
    FILE *stream = fdopen(file, "r");
    return !stream || getc(stream) != 'a';
}

static void end_process(void *status) {
    _exit(*(int *)status);
}

static int cancel_itself(void) {
    int status = 3;
    pthread_cleanup_push(end_process, &status);
    if (pthread_cancel(pthread_self())) return 1;
    write(file, "", 0);
    pthread_cleanup_pop(0);
    return 2;
}

static int cancel_itself_and_test(void) {
    int status = 3;
    pthread_cleanup_push(end_process, &status);
    if (pthread_cancel(pthread_self())) return 1;
    pthread_testcancel();
    pthread_cleanup_pop(0);
    return 2;
}

static void cancel_in_handler(int signal) {
    pthread_cancel(pthread_self());
}

// There is no other thread, and the program uses no part of cancellation before the system call waits.
static int cancel_itself_while_it_waits(void) {
    int status = 3;
    pthread_cleanup_push(end_process, &status);
    if (signal(SIGALRM, cancel_in_handler) == SIG_ERR) return 1;
    ualarm(50000, 0);
    pause();
    pthread_cleanup_pop(0);
    return 2;
}

static void *cancel_after_a_while(void *thread) {
    usleep(20000);
    return pthread_cancel(*(pthread_t *)thread) ? thread : NULL;
}

static int cancel_main_thread(void) {
    pthread_t main_thread = pthread_self(), thread;
    if (pthread_create(&thread, NULL, cancel_after_a_while, &main_thread)) return 1;
    int status = 3;
    pthread_cleanup_push(end_process, &status);
    char byte;
    read(empty_pipe[0], &byte, 1);
    pthread_cleanup_pop(0);
    return 2;
}

static void set_flag(void *flag) {
    *(int *)flag = 1;
}

static void *wait_for_byte(void *cleaned_up) {
    char byte;
    pthread_cleanup_push(set_flag, cleaned_up);
    read(empty_pipe[0], &byte, 1);
    pthread_cleanup_pop(0);
    return NULL;
}

static int cancel_thread(void) {
    pthread_t thread;
    int cleaned_up = 0;
    void *result;
    if (pthread_create(&thread, NULL, wait_for_byte, &cleaned_up)) return 1;
    usleep(20000);
    if (pthread_cancel(thread) || pthread_join(thread, &result)) return 2;
    return result != PTHREAD_CANCELED || !cleaned_up ? 3 : 0;
}

static int do_nothing(void) {
    return 0;
}

static int wait_for_aio(struct aiocb *operation) {
    const struct aiocb *const list[] = { operation };
    while (aio_error(operation) == EINPROGRESS) aio_suspend(list, 1, NULL);
    return aio_error(operation);
}

static int use_aio(void) {
    FILE *stream = fdopen(empty_pipe[0], "r");
    char bytes[4] = { 0 };
    struct aiocb operation = { .aio_fildes = empty_pipe[0], .aio_buf = bytes, .aio_nbytes = 3 };
    if (!stream || aio_read(&operation) || aio_error(&operation) != EINPROGRESS) return 1;
    if (write(empty_pipe[1], "abc", 3) != 3) return 2;
    if (wait_for_aio(&operation) || aio_return(&operation) != 3 || strcmp(bytes, "abc")) return 3;

    if (aio_read(&operation)) return 4;
    usleep(20000);
    if (run(do_nothing)) return 5;
    if (aio_error(&operation) != EINPROGRESS) return 6;
    if (fclose(stream) || wait_for_aio(&operation) != ECANCELED) return 7;

    // For a new file descriptor, this needs a lock that `fork` had, too.
    operation.aio_fildes = file;
    if (aio_write(&operation) || wait_for_aio(&operation)) return 8;
    return aio_return(&operation) != 3;
}

int main(void) {
    char name[] = "/tmp/wazig-on-demand-XXXXXX";
    if ((file = mkstemp(name)) < 0 || unlink(name) || pipe(empty_pipe)) return 1;

    if (run(write_stream) || !file_is("abc")) return 2;
    if (run(write_stream_in_last_thread) || !file_is("abc")) return 3;
    if (run(write_stdout) || !file_is("first second")) return 4;
    // The processes share the position in the file.
    if (write(file, "abc", 3) != 3 || lseek(file, 0, SEEK_SET)) return 5;
    if (run(read_stream) || lseek(file, 0, SEEK_CUR) != 1) return 6;

    if (run(cancel_itself) != 3) return 7;
    if (run(cancel_itself_and_test) != 3) return 8;
    if (run(cancel_itself_while_it_waits) != 3) return 9;
    if (run(cancel_main_thread) != 3) return 10;
    if (run(cancel_thread)) return 11;
    if (lseek(file, 0, SEEK_SET) || ftruncate(file, 0)) return 12;
    if (run(use_aio) || !file_is("abc")) return 13;
    return 0;
}
