#include <iostream>

#ifndef __cpp_exceptions
#error "__cpp_exceptions must be enabled"
#endif
#ifndef __EXCEPTIONS
#error "__EXCEPTIONS must be enabled"
#endif
#ifndef __GXX_RTTI
#error "RTTI must remain enabled"
#endif

int main() {
    try {
        throw 42;
    } catch (int value) {
        std::cout << "caught=" << value << '\n';
    }
}
