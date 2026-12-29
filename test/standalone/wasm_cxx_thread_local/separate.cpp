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

int main() {
  std::thread thread([] { value.text = "from the thread"; });
  thread.join();
  std::puts(value.text.c_str());
}
