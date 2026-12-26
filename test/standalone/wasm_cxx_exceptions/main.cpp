#include <cstdio>
#include <stdexcept>

static void thrower(int x) {
    if (x) throw std::runtime_error("boom");
}

static int rethrower() {
    try {
        throw 42;
    } catch (...) {
        throw;
    }
}

int main(int argc, char **) {
    try {
        thrower(argc);
        return 1;
    } catch (const std::exception &e) {
        std::printf("caught: %s\n", e.what());
    }
    try {
        rethrower();
        return 2;
    } catch (int value) {
        std::printf("rethrown: %d\n", value);
    }
    return 0;
}
