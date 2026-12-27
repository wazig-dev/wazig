#include <cstdio>

extern "C" void run_child() {
    bool should_throw = false;
    if (should_throw) {
        throw 7;
    }
    std::printf("guarded=%d\n", 107);
}
