#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <thread>

#ifdef COOP_THREADS

static std::atomic<int> destroyed;

struct Guard {
  ~Guard() { ++destroyed; }
};

thread_local Guard guard;

static void worker() { (void)guard; }

int main() {
  (void)guard;
  std::thread thread(worker);
  thread.join();
  if (destroyed != 1)
    std::abort();
  std::puts("worker tls dtor ok");
}

#else

static bool destroyed;

struct Guard {
  ~Guard() { destroyed = true; }
};

thread_local Guard guard;

static void check() {
  if (!destroyed)
    std::abort();
  std::puts("single tls dtor ok");
}

int main() {
  std::atexit(check);
  (void)guard;
}

#endif
