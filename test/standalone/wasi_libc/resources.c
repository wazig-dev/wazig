// A component that provides a resource, and with `USER`, another one that uses it. They have the types that C code from
// wit-bindgen has. The representation of the resource is a pointer. On wasm64, it is still 32 bits for the host.
#include <stdint.h>

#define CHECK(condition) do { if (!(condition)) __builtin_trap(); } while (0)

#ifdef USER
#define IMPORT(name) __attribute__((import_module("test:resources/counters"), import_name(name)))

IMPORT("[constructor]counter") int32_t new_counter(int32_t start);
IMPORT("[method]counter.next") int32_t next(int32_t self, int32_t step);
IMPORT("[method]counter.add") int32_t add(int32_t self, int32_t other);
IMPORT("[resource-drop]counter") void drop_counter(int32_t handle);
IMPORT("count") int32_t count(void);

__attribute__((export_name("run"))) int32_t run(void) {
    const int32_t a = new_counter(5), b = new_counter(30);
    CHECK(next(a, 2) == 7);
    CHECK(add(b, a) == 37);
    CHECK(count() == 2);
    drop_counter(a);
    CHECK(count() == 1);
    drop_counter(b);
    return count();
}
#else
#define IMPORT(name) __attribute__((import_module("[export]test:resources/counters"), import_name(name)))
#define EXPORT(name) __attribute__((export_name("test:resources/counters#" name)))

typedef struct { uint32_t value; int is_used; } counter_t;

static counter_t counters[4];

IMPORT("[resource-new]counter") int32_t new_handle(int32_t counter);
IMPORT("[resource-rep]counter") int32_t counter_of(int32_t handle);

EXPORT("[constructor]counter") int32_t construct(int32_t start) {
    counter_t *counter = counters;
    while (counter->is_used) counter++;
    *counter = (counter_t){ start, 1 };
    const int32_t handle = new_handle((int32_t)(uintptr_t)counter);
    CHECK((counter_t *)(uintptr_t)counter_of(handle) == counter);
    return handle;
}

EXPORT("[method]counter.next") int32_t next(uint8_t *self, int32_t step) {
    return ((counter_t *)self)->value += step;
}

EXPORT("[method]counter.add") int32_t add(uint8_t *self, uint8_t *other) {
    return ((counter_t *)self)->value += ((counter_t *)other)->value;
}

EXPORT("[dtor]counter") void destroy(counter_t *counter) { counter->is_used = 0; }

EXPORT("count") int32_t count(void) {
    int32_t result = 0;
    for (int i = 0; i < 4; i++) result += counters[i].is_used;
    return result;
}
#endif
