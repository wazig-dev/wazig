#include <setjmp.h>
#include <pthread.h>
#include <stdlib.h>

enum { thread_count = 3 };

static pthread_barrier_t ready;
static int results[thread_count];

static void check(int ok) {
    if (!ok)
        abort();
}

static void wait(void) {
    const int result = pthread_barrier_wait(&ready);
    check(result == 0 || result == PTHREAD_BARRIER_SERIAL_THREAD);
}

static void *worker(void *raw_id) {
    const int id = *(const int *)raw_id;
    jmp_buf env;
    const int value = setjmp(env);
    if (value == 0) {
        wait();
        longjmp(env, id + 11);
    }
    results[id] = value;
    return NULL;
}

int main(void) {
    pthread_t threads[thread_count];
    int ids[thread_count];
    check(pthread_barrier_init(&ready, NULL, thread_count + 1) == 0);
    for (int i = 0; i != thread_count; ++i) {
        ids[i] = i;
        check(pthread_create(&threads[i], NULL, worker, &ids[i]) == 0);
    }
    wait();
    for (int i = 0; i != thread_count; ++i) {
        check(pthread_join(threads[i], NULL) == 0);
        check(results[i] == i + 11);
    }
    check(pthread_barrier_destroy(&ready) == 0);
    return 0;
}
