#include <cstdio>

struct Guard {
  ~Guard() { std::puts("destroyed bitcode guard"); }
};

extern "C" void throw_from_bitcode() {
  Guard guard;
  throw 42;
}
