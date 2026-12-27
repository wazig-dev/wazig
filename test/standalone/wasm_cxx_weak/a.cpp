#include "shared.hpp"

__attribute__((weak)) int override_value = 1;

extern "C" uintptr_t address_a() {
    return reinterpret_cast<uintptr_t>(&shared_value);
}

extern "C" int virtual_a() {
    Base value;
    return value.value();
}

extern "C" int weak_read() {
    return override_value;
}

extern "C" void throw_error() {
    throw Error{42};
}
