#include <cstdio>
#include <stdexcept>

void thrower(int);
int rethrower();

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
