#include <pthread.h>
#include <sched.h>
#include <stdio.h>

#ifndef NO_THREAD_LOCAL
static _Thread_local int mine = 7;
#endif
static int finished;
static int wrong;

static void *work(void *argument) {
    int id = *(int *)argument;
#ifndef NO_THREAD_LOCAL
    if (mine != 7) wrong++;
    mine = id;
#endif
    for (int i = 0; i < 10; i++) {
#ifndef NO_THREADS
        sched_yield();
#endif
#ifndef NO_THREAD_LOCAL
        if (mine != id) wrong++;
#endif
    }
    finished++;
    return NULL;
}

int main(void) {
    int ids[4] = {100, 101, 102, 103};
#ifdef NO_THREADS
    work(&ids[0]);
#else
    pthread_t threads[4];
    for (int i = 0; i < 4; i++) {
        if (pthread_create(&threads[i], NULL, work, &ids[i])) return 1;
    }
    for (int i = 0; i < 4; i++) pthread_join(threads[i], NULL);
#ifndef NO_THREAD_LOCAL
    if (mine != 7) wrong++;
#endif
#endif
    printf("%d finished, %d wrong\n", finished, wrong);
}