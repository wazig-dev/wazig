#include <pthread.h>
#include <sched.h>
#include <stdio.h>

_Thread_local int tls_value = 7;
extern int *tls_address(void);

static int wrong;

static void check(int expected) {
    if (tls_address() != &tls_value || *tls_address() != expected) wrong++;
}

static void *work(void *argument) {
    int id = *(int *)argument;
    check(7);
    *tls_address() = id;
    for (int i = 0; i < 5; i++) {
        sched_yield();
        check(id);
    }
    return NULL;
}

int main(void) {
    int ids[3] = {100, 101, 102};
    pthread_t threads[3];
    for (int i = 0; i < 3; i++) {
        if (pthread_create(&threads[i], NULL, work, &ids[i])) return 1;
        check(7);
    }
    for (int i = 0; i < 3; i++) {
        pthread_join(threads[i], NULL);
        check(7);
    }
    printf("%d wrong\n", wrong);
}
