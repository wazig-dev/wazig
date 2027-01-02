// A library, the program, and libc use different versions of WASI 0.2, but the same pollable.
#define IMPORT(module, name) __attribute__((import_module(module), import_name(name)))

// The metadata of an object is for this version.
IMPORT("wasi:clocks/monotonic-clock@0.2.0", "subscribe-duration") int subscribe_duration(unsigned long long nanoseconds);
IMPORT("wasi:io/poll@0.2.0", "[method]pollable.block") void block_0_2_0(int pollable);
// And a WIT file is for this one.
IMPORT("wasi:io/poll@0.2.8", "[method]pollable.block") void block_0_2_8(int pollable);
IMPORT("wasi:io/poll@0.2.8", "[resource-drop]pollable") void drop(int pollable);

static void wait(void) {
    int pollable = subscribe_duration(1000);
    block_0_2_8(pollable);
    block_0_2_0(pollable);
    drop(pollable);
}

#ifdef OTHER_PACKAGES
IMPORT("test:shapes/shape@1.0.0", "make") int make_1_0(void);
IMPORT("test:shapes/shape@1.0.0", "[stream-read-0]make") int read_1_0(int stream, int *shapes, int count);
IMPORT("test:shapes/shape@1.1.0", "make") int make_1_1(void);
IMPORT("test:shapes/shape@1.1.0", "[stream-read-0]make") int read_1_1(int stream, int *shapes, int count);
IMPORT("test:shapes/shape@1.0.0", "[method]shape.name") void get_name(int shape, void *result);
IMPORT("test:shapes/shape@1.1.0", "[method]shape.area") double get_area(int shape);
IMPORT("test:shapes/shape@1.1.0", "[resource-drop]shape") void drop_shape(int shape);

static void take(int shape) {
    void *name[2];
    int shapes[2];
    get_name(shape, name);
    if (read_1_0(make_1_1(), &shapes[0], 1) && read_1_1(make_1_0(), &shapes[1], 1)) get_area(shapes[1]);
    drop_shape(shape);
}
__attribute__((export_name("test:shapes/user@1.0.0#take"))) void take_1_0(int shape) { take(shape); }
__attribute__((export_name("test:shapes/user@1.1.0#take"))) void take_1_1(int shape) { take(shape); }
#elif defined(NO_LIBC)
__attribute__((export_name("wasi:cli/run@0.2.8#run"))) int run(void) {
    wait();
    return 0;
}
#else
#include <stdio.h>

int main(void) {
    wait();
    // Uses version 0.2.6.
    puts("ok");
    return 0;
}
#endif
