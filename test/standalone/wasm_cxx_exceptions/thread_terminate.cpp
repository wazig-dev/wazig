#include <cstdio>
#include <cstdlib>
#include <exception>
#include <stdexcept>
#include <thread>

int main() {
    std::set_terminate([] {
        try {
            std::exception_ptr exception = std::current_exception();
            if (exception) std::rethrow_exception(exception);
            std::puts("terminated without an exception");
        } catch (const std::exception &err) {
            std::printf("terminated: %s\n", err.what());
        }
        std::fflush(stdout);
        std::_Exit(0);
    });
    std::thread thread([] { throw std::runtime_error("boom"); });
    thread.join();
    return 1;
}
