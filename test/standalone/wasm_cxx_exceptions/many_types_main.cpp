#include <cstdio>

int call_many_types(void *f);

__attribute__((noinline)) static void throw_int(int value) { throw value; }

int main(int argc, char **) {
    if (argc > 100) return call_many_types(nullptr);
    try {
        throw_int(5);
    } catch (int value) {
        std::printf("caught %d\n", value);
    }
}