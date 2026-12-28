// `errno` has to be the same variable in C++ code, in Zig code, in libc, and in libc++, also if LTO
// merges them, and if the CPU has thread-local storage.
#include <cerrno>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <iostream>
#include <string>
#include <system_error>

extern "C" int zigGetErrno(void);
extern "C" void zigSetErrno(int value);

// libc++ and libc++abi may not have any thread-local data without exceptions.
thread_local int thread_local_data = 1;

#define CHECK(condition) \
    if (!(condition)) { \
        std::printf("line %d: errno is %d\n", __LINE__, errno); \
        return 1; \
    }

int main() {
    thread_local_data += 1;
    CHECK(std::stoi("42") == 42);

    // libc++ gets the error from `errno`.
    std::error_code error;
    std::filesystem::file_size("/missing", error);
    CHECK(error == std::errc::no_such_file_or_directory);

    errno = 0;
    CHECK(std::strtol("99999999999999999999", nullptr, 10) == LONG_MAX);
    CHECK(errno == ERANGE);
    CHECK(zigGetErrno() == ERANGE);

    zigSetErrno(EINTR);
    CHECK(errno == EINTR);
    CHECK(thread_local_data == 2);

    std::cout << "ok" << std::endl;
    return 0;
}
