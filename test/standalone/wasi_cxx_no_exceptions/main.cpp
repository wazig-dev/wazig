#include <any>
#include <iostream>
#include <string>
#include <variant>
#include <vector>
#ifdef WASIP3
#include <thread>
#endif

#ifdef __cpp_exceptions
#error "__cpp_exceptions must be disabled"
#endif
#ifdef __EXCEPTIONS
#error "__EXCEPTIONS must be disabled"
#endif
#ifndef __GXX_RTTI
#error "RTTI must remain enabled"
#endif

struct Base {
    virtual ~Base() = default;
};

struct Derived : Base {};

int main() {
    std::vector<int> vector{1, 2, 3};
    std::string string = "wazig";
    std::any any = 7;
    std::variant<int, std::string> variant = "ok";
    Derived derived;
    Base* base = &derived;
    std::cout << "vector=" << vector.size()
              << " string=" << string
              << " stoi=" << std::stoi("42")
              << " any=" << std::any_cast<int>(any)
              << " variant=" << std::get<std::string>(variant)
              << " rtti=" << (dynamic_cast<Derived*>(base) == &derived ? "ok" : "bad") << '\n';
#ifdef WASIP3
    std::thread thread([] { std::cout << "thread=ok\n"; });
    thread.join();
#endif
}
