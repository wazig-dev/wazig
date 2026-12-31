// Functions that change something in all threads, or that wait for the other ones.

#define _GNU_SOURCE
#include <errno.h>
#include <grp.h>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/fsuid.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            fprintf(stderr, "%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            exit(1); \
        } \
    } while (0)

// On Linux, each thread has its own user and groups.
struct ids {
    uid_t users[3];
    gid_t groups[3], more_groups[32];
    int count;
};

static struct ids get_ids(void) {
    struct ids ids;
    memset(&ids, 0, sizeof(ids));
    CHECK(getresuid(&ids.users[0], &ids.users[1], &ids.users[2]) == 0);
    CHECK(getresgid(&ids.groups[0], &ids.groups[1], &ids.groups[2]) == 0);
    CHECK((ids.count = getgroups(32, ids.more_groups)) >= 0);
    return ids;
}

static sem_t question, answer;
static struct ids other_ids;

static void *tell_ids(void *arg) {
    for (;;) {
        while (sem_wait(&question)) {}
        other_ids = get_ids();
        sem_post(&answer);
    }
}

// Returns the IDs of both threads.
static struct ids common_ids(void) {
    sem_post(&question);
    while (sem_wait(&answer)) {}
    struct ids ids = get_ids();
    CHECK(memcmp(&ids, &other_ids, sizeof(ids)) == 0);
    return ids;
}

// Some CPUs also have old syscalls that only use the lower 16 bits, which are 0 here. That would be root.
static void test_large_ids(void) {
    CHECK(setfsuid(65536) == 0 && setfsuid(-1) == 65536 && setfsuid(3000000000) == 65536);
    CHECK((uid_t)setfsuid(0) == 3000000000);
    CHECK(setfsgid(65536) == 0 && setfsgid(-1) == 65536 && setfsgid(3000000000) == 65536);
    CHECK((gid_t)setfsgid(0) == 3000000000);

    char *arguments[] = {"sh", "-c", "test $(id -u) = 65536 && test $(id -g) = 131072", NULL};
    char *environment[] = {"PATH=/usr/bin:/bin", NULL};
    posix_spawnattr_t attributes;
    pid_t pid;
    int status;
    CHECK(posix_spawnattr_init(&attributes) == 0 && posix_spawnattr_setflags(&attributes, POSIX_SPAWN_RESETIDS) == 0);
    CHECK(setresgid(131072, 0, 0) == 0 && setresuid(65536, 0, 0) == 0);
    CHECK(posix_spawn(&pid, "/bin/sh", NULL, &attributes, arguments, environment) == 0);
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(setresuid(0, 0, 0) == 0 && setresgid(0, 0, 0) == 0);
}

static void test_ids(void) {
    gid_t two[] = {5, 6}, one = 65536;
    if (setgroups(2, two)) {
        CHECK(errno == EPERM && !getenv("IS_ROOT"));
        return;
    }
    test_large_ids();

    pthread_t thread;
    CHECK(sem_init(&question, 0, 0) == 0 && sem_init(&answer, 0, 0) == 0);
    CHECK(pthread_create(&thread, NULL, tell_ids, NULL) == 0);
    CHECK(common_ids().count == 2);

    CHECK(setgroups(1, &one) == 0);
    struct ids ids = common_ids();
    CHECK(ids.count == 1 && ids.more_groups[0] == 65536);
    CHECK(setgroups(0, NULL) == 0 && common_ids().count == 0);
    CHECK(initgroups("nobody", 8) == 0 && common_ids().count >= 1);
    CHECK(setgroups(-1, &one) == -1 && errno == EINVAL && common_ids().count >= 1);

    CHECK(setregid(65537, 65538) == 0);
    ids = common_ids();
    CHECK(ids.groups[0] == 65537 && ids.groups[1] == 65538 && ids.groups[2] == 65538);
    CHECK(setreuid(65539, 65540) == 0);
    ids = common_ids();
    CHECK(ids.users[0] == 65539 && ids.users[1] == 65540 && ids.users[2] == 65540);

    // Now there is no permission any more.
    CHECK(setgroups(2, two) == -1 && errno == EPERM);
    CHECK(setreuid(0, 0) == -1 && errno == EPERM);
    common_ids();
}

// `pthread_barrier_wait` and `pthread_mutex_unlock` call these, if other processes can use the memory too.
void __vm_lock(void);
void __vm_unlock(void);

static sem_t locked;
static atomic_int unlocked;

static void *use_memory(void *arg) {
    __vm_lock();
    sem_post(&locked);
    usleep(50000);
    unlocked = 1;
    __vm_unlock();
    return NULL;
}

static void test_unmap(int again) {
    size_t size = sysconf(_SC_PAGESIZE);
    pthread_t thread;
    void *memory = mmap(NULL, size, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(memory != MAP_FAILED && sem_init(&locked, 0, 0) == 0);
    unlocked = 0;
    CHECK(pthread_create(&thread, NULL, use_memory, NULL) == 0);
    while (sem_wait(&locked)) {}
    if (again) {
        CHECK(mmap(memory, size, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == memory);
    } else {
        CHECK(munmap(memory, size) == 0);
    }
    CHECK(unlocked);
    CHECK(pthread_join(thread, NULL) == 0);
}

// Functions that need all threads, and those that start or end one, have this lock.
void __tl_lock(void);
void __tl_unlock(void);

static void *use_thread_list(void *arg) {
    __tl_lock();
    sem_post(&locked);
    usleep(50000);
    __tl_unlock();
    return NULL;
}

static void test_vfork(void) {
    pthread_t thread;
    volatile int has_same_memory = 0;
    int status, result;
    CHECK(sem_init(&locked, 0, 0) == 0);
    CHECK(pthread_create(&thread, NULL, use_thread_list, NULL) == 0);
    while (sem_wait(&locked)) {}
    pid_t pid = vfork();
    if (pid == 0) {
        has_same_memory = 1;
        _exit(setuid(getuid()) ? 1 : 0);
    }
    CHECK(pid > 0);
    for (int i = 0; (result = waitpid(pid, &status, WNOHANG)) == 0 && i < 1000; i++) usleep(10000);
    // While it waits for a lock, no other signal can end it.
    if (result == 0) kill(pid, SIGKILL);
    CHECK(result == pid && status == 0);
#if defined(__x86_64__) || defined(__i386__)
    CHECK(has_same_memory);
#endif
    CHECK(pthread_join(thread, NULL) == 0);
}

int main(void) {
    test_unmap(0);
    test_unmap(1);
    test_vfork();
    test_ids();
    return 0;
}
