#include <stdexcept>

void thrower(int x) {
    if (x) throw std::runtime_error("boom");
}

int rethrower() {
    try {
        throw 42;
    } catch (...) {
        throw;
    }
}
