#include <cstdio>
#include <stdexcept>
#include <variant>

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
    try {
        std::variant<int, double> value(42);
        (void)std::get<double>(value);
        return 3;
    } catch (const std::bad_variant_access &e) {
        std::printf("variant: %s\n", e.what());
    }
    return 0;
}
