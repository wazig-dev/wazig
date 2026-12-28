__attribute__((export_name("run"))) double run(double x, double y) { return __builtin_fmod(x, y); }

// Only fmod.c calls this function, which LLVM does not know when it compiles this file.
double scale(double x) { return x * 100; }
