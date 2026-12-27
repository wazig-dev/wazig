#include <cstdio>

extern "C" void throw_from_bitcode();

int main() {
  try {
    throw_from_bitcode();
  } catch (int value) {
    std::printf("caught bitcode: %d\n", value);
  }
}
