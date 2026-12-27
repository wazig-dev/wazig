#include "shared.hpp"

extern "C" uintptr_t address_a();
extern "C" int virtual_a();
extern "C" int weak_read();
extern "C" void throw_error();

int override_value = 9;

static uintptr_t address_b() {
    return reinterpret_cast<uintptr_t>(&shared_value);
}

static int virtual_b() {
    Base value;
    return value.value();
}

int main() {
    if (address_a() != address_b()) return 1;
    if (weak_read() != 9 || override_value != 9) return 2;
    if (virtual_a() != 41 || virtual_b() != 41) return 3;
    try {
        throw_error();
    } catch (const Error& error) {
        return error.value == 42 ? 0 : 4;
    } catch (...) {
        return 5;
    }
    return 6;
}
