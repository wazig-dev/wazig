#include <cstdio>
#include <vector>

extern "C" void run_child() {
    std::vector<int> values{1, 2, 3};
    std::printf("child-vector=%zu\n", values.size());
}
