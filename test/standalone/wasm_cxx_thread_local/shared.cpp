#include <cstdio>
#include <string>
#include <thread>

struct Value {
  std::string text = "initial";
  ~Value() {
    std::printf("destroyed: %s\n", text.c_str());
    text = "destroyed";
  }
};

thread_local Value value;

// Built without threads, so all threads share `value`. It has to live until the program exits.
int main() {
  std::thread thread([] { value.text = "from the thread"; });
  thread.join();
  std::puts(value.text.c_str());
}
