// Each object with this code has the inline function, but a program only keeps one of them. Nothing of DWARF is
// in the section of `number`.
extern "C" __declspec(dllexport) inline int shared(int x) { return x + 1; }

__attribute__((section(".debug_numbers"))) static volatile int number = 2;

extern "C" __declspec(dllexport) int NAME(int x) { return shared(x) * number; }
