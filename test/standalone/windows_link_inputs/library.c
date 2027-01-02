// Two static libraries have this code, each with another name for the last function.

__declspec(selectany) int common = 1;

__attribute__((weak)) int shared(void) { return common; }

// The linker makes one list of these. One of them is writable, the other one is not.
__attribute__((section(".CRT$XLB"), used)) static void *writable;
__attribute__((section(".CRT$XLC"), used)) static void *const read_only;

// The object is smaller than this.
static volatile char uninitialized[1 << 20];

int NAME(void) { return shared() + common + uninitialized[common]; }
