#include <cstdio>
#include <cstdlib>
#include <exception>
#include <stdexcept>
#include <thread>

struct Guard {
  int value = 1;
  ~Guard() noexcept(false) { throw std::runtime_error("boom"); }
};

thread_local Guard guard;

int main() {
  std::set_terminate([] {
    try {
      std::rethrow_exception(std::current_exception());
    } catch (const std::exception &err) {
      std::printf("terminated: %s\n", err.what());
    }
    std::fflush(stdout);
    std::_Exit(0);
  });
  std::thread thread([] { guard.value = 2; });
  thread.join();
  return 1;
}
