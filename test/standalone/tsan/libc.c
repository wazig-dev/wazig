// Without arguments, this has no data race. It uses functions that the thread sanitizer replaces, and
// functions of libc that call them.
#define _GNU_SOURCE
#include <assert.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int counter;
static int ready;
static int destroyed;
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
static pthread_key_t key;
static _Thread_local int thread_local_value = 7;
static jmp_buf buf;
static sigjmp_buf signal_buf;

static void *race(void *arg) {
    for (int i = 0; i < 1000; i += 1) counter += 1;
    return arg;
}

static void destroy(void *value) {
    free(value);
    __atomic_fetch_add(&destroyed, 1, __ATOMIC_SEQ_CST);
}

static void *work(void *arg) {
    assert(thread_local_value == 7);
    thread_local_value = 8;
    pthread_setspecific(key, strdup("value"));
    pthread_mutex_lock(&mutex);
    while (!ready) pthread_cond_wait(&cond, &mutex);
    counter += 1;
    pthread_mutex_unlock(&mutex);
    return arg;
}

static void jump(int depth) {
    if (depth) jump(depth - 1);
    longjmp(buf, 3);
}

static void onSignal(int signal) {
    siglongjmp(signal_buf, signal);
}

int main(int argc, char **argv) {
    pthread_t threads[4];
    if (argc > 1) {
        for (int i = 0; i < 2; i += 1) assert(!pthread_create(&threads[i], NULL, race, NULL));
        for (int i = 0; i < 2; i += 1) pthread_join(threads[i], NULL);
        return 0;
    }

    pthread_key_create(&key, destroy);
    for (int i = 0; i < 4; i += 1) assert(!pthread_create(&threads[i], NULL, work, &threads[i]));
    pthread_mutex_lock(&mutex);
    ready = 1;
    pthread_cond_broadcast(&cond);
    pthread_mutex_unlock(&mutex);
    for (int i = 0; i < 4; i += 1) {
        void *result;
        assert(!pthread_join(threads[i], &result) && result == &threads[i]);
    }
    assert(counter == 4 && destroyed == 4 && thread_local_value == 7);

    const int value = setjmp(buf);
    if (value == 0) jump(5);
    assert(value == 3);
    signal(SIGUSR1, onSignal);
    for (volatile int i = 0; i < 2; i += 1) {
        const int number = sigsetjmp(signal_buf, 1);
        if (number == 0) raise(SIGUSR1);
        assert(number == SIGUSR1);
    }

    // libc allocates memory here, and the thread sanitizer frees it.
    char *line = NULL;
    size_t size = 0;
    FILE *file = tmpfile();
    assert(file && fputs("a line\n", file) >= 0);
    rewind(file);
    assert(getline(&line, &size, file) == 7 && !strcmp(line, "a line\n"));
    free(line);
    fclose(file);
    assert(asprintf(&line, "%s %d %.1f", "text", 42, 1.5) == 11 && !strcmp(line, "text 42 1.5"));
    free(line);

    const pid_t child = fork();
    if (child == 0) _exit(5);
    int status;
    assert(waitpid(child, &status, 0) == child && WEXITSTATUS(status) == 5);

    puts("ok");
    return 0;
}
