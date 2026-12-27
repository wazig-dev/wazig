#include <cstdio>
#include <cstdlib>
#include <exception>
#include <thread>

int main() {
    std::set_terminate([] {
        std::puts("terminated");
        std::fflush(stdout);
        std::_Exit(0);
    });
    std::thread thread([] { throw 1; });
    thread.join();
    return 1;
}
