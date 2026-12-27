#include <cstdlib>
#include <exception>
#include <future>
#include <pthread.h>
#include <thread>

namespace {

constexpr int thread_count = 3;

pthread_barrier_t unwind_ready;
pthread_barrier_t unwind_release;
pthread_barrier_t catch_ready;
pthread_barrier_t catch_release;
std::exception_ptr caught[thread_count];
bool unwinding_seen[thread_count];

void check(bool ok) {
    if (!ok)
        std::abort();
}

void wait(pthread_barrier_t *barrier) {
    const int result = pthread_barrier_wait(barrier);
    check(result == 0 || result == PTHREAD_BARRIER_SERIAL_THREAD);
}

struct thread_error {
    int id;
};

struct wait_while_unwinding {
    int id;

    ~wait_while_unwinding() {
        check(std::uncaught_exceptions() == 1);
        unwinding_seen[id] = true;
        wait(&unwind_ready);
        wait(&unwind_release);
    }
};

void throw_from_thread(int id) {
    check(std::uncaught_exceptions() == 0);
    try {
        wait_while_unwinding guard{id};
        throw thread_error{id};
    } catch (const thread_error &error) {
        check(error.id == id);
        check(std::uncaught_exceptions() == 0);
        caught[id] = std::current_exception();
        check(caught[id] != nullptr);
        wait(&catch_ready);
        std::this_thread::yield();
        wait(&catch_release);
        check(std::uncaught_exceptions() == 0);
    }
}

void check_main_exception(int value) {
    try {
        throw value;
    } catch (int caught_value) {
        check(caught_value == value);
        check(std::uncaught_exceptions() == 0);
        auto current = std::current_exception();
        check(current != nullptr);
        try {
            std::rethrow_exception(current);
        } catch (int rethrown) {
            check(rethrown == value);
        }
    }
}

} // namespace

int main() {
    check(pthread_barrier_init(&unwind_ready, nullptr, thread_count + 1) == 0);
    check(pthread_barrier_init(&unwind_release, nullptr, thread_count + 1) == 0);
    check(pthread_barrier_init(&catch_ready, nullptr, thread_count + 1) == 0);
    check(pthread_barrier_init(&catch_release, nullptr, thread_count + 1) == 0);

    std::thread threads[thread_count];
    for (int i = 0; i != thread_count; ++i)
        threads[i] = std::thread(throw_from_thread, i);

    wait(&unwind_ready);
    check(std::uncaught_exceptions() == 0);
    check_main_exception(41);
    wait(&unwind_release);

    wait(&catch_ready);
    check(std::uncaught_exceptions() == 0);
    check_main_exception(42);
    wait(&catch_release);

    for (int i = 0; i != thread_count; ++i) {
        threads[i].join();
        check(unwinding_seen[i]);
        try {
            std::rethrow_exception(caught[i]);
        } catch (const thread_error &error) {
            check(error.id == i);
        }
    }

    std::exception_ptr transferred;
    std::thread producer([&] {
        try {
            throw 73;
        } catch (...) {
            transferred = std::current_exception();
        }
    });
    producer.join();
    std::thread consumer([&] {
        try {
            std::rethrow_exception(transferred);
        } catch (int value) {
            check(value == 73);
        }
    });
    consumer.join();

    std::promise<int> promise;
    std::future<int> future = promise.get_future();
    std::thread future_thread([&] {
        try {
            throw thread_error{99};
        } catch (...) {
            promise.set_exception(std::current_exception());
        }
    });
    future_thread.join();
    try {
        (void)future.get();
        check(false);
    } catch (const thread_error &error) {
        check(error.id == 99);
    }

    check(pthread_barrier_destroy(&catch_release) == 0);
    check(pthread_barrier_destroy(&catch_ready) == 0);
    check(pthread_barrier_destroy(&unwind_release) == 0);
    check(pthread_barrier_destroy(&unwind_ready) == 0);
    return 0;
}
