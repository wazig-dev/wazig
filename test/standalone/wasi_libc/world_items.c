#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define IMPORT(module, name) __attribute__((import_module(module), import_name(name)))
#define EXPORT(name) __attribute__((export_name(name)))

typedef struct { int32_t x, y; } point;
typedef struct { char *ptr; size_t len; } string;

__attribute__((constructor)) static void start(void) { puts("started"); }

#ifdef IMPORTER
IMPORT("$root", "[constructor]log") void new_log(const char *name, size_t len, void *result);
IMPORT("$root", "[method]log.write") void write_log(int32_t log, int32_t x, int32_t y);
IMPORT("$root", "[method][get]log.level") int32_t log_level(int32_t log);
IMPORT("$root", "[method][set]log.level") void set_log_level(int32_t log, int32_t level);
IMPORT("$root", "[resource-drop]log") void drop_log(int32_t log);
IMPORT("$root", "add") void add(int32_t x, int32_t y, int32_t log, void *result);
IMPORT("$root", "count") int32_t count(const void *words, size_t len, int32_t limit0, int32_t limit1);
IMPORT("$root", "[get]limit") int32_t limit(void);
IMPORT("$root", "[set]limit") int32_t set_limit(int32_t limit);
// The component also needs the getters of these.
IMPORT("feed", "[stream-new-0][set]data") int64_t new_data(void);
IMPORT("$root", "[stream-new-0][set]rest") int64_t new_rest(void);
IMPORT("other", "move") void move(int32_t x, int32_t y, point *result);
IMPORT("other", "later") int32_t later(int32_t x);
IMPORT("other", "[async-lower]later") int32_t start_later(int32_t x, int32_t *result);
IMPORT("second-shapes", "center") void center(const point *points, size_t len, point *result);

static int running;
EXPORT("[get]running") int32_t is_running(void) { return running; }
EXPORT("[set]running") void set_running(int32_t value) { running = value; }

EXPORT("run") void run(void) {
    struct { uint8_t is_err; int32_t log; size_t len; } made;
    new_log("log", 3, &made);
    if (made.is_err) abort();
    point p;
    move(1, 2, &p);
    center(&p, 1, &p);
    set_log_level(made.log, log_level(made.log) + 1);
    write_log(made.log, p.x, p.y);
    drop_log(made.log);
    add(p.x, p.y, made.log, &made);
    struct { string name; uint32_t count; } words[] = {{{"word", 4}, 1}};
    if (count(words, 1, 2, 3)) abort();
    if (start_later(later(1), &p.x) != 0) abort();
    if (set_limit(limit() + 1)) abort();
    if (new_data() == new_rest()) abort();
}
#else
EXPORT("greet") string *greet(const char *name, size_t len, int32_t x, int32_t y, int32_t mood) {
    static string result;
    static char text[100];
    result.ptr = text;
    result.len = snprintf(text, sizeof text, "%.*s is %s at %d, %d", (int)len, name, mood ? "sad" : "glad", x, y);
    return &result;
}

EXPORT("sum") point *sum(const point *points, size_t len) {
    static point result;
    result = (point){0, 0};
    for (size_t i = 0; i < len; i++) {
        result.x += points[i].x;
        result.y += points[i].y;
    }
    return &result;
}

IMPORT("[export]tally", "[resource-new]counter") int32_t new_counter(int32_t *counter);
IMPORT("[export]tally", "[resource-rep]counter") int32_t *counter_of(int32_t handle);
IMPORT("[export]tally", "[resource-drop]counter") void drop_handle(int32_t handle);

static int counters;

typedef struct { uint8_t is_err; union { int32_t value; string message; }; } value_or_message;

EXPORT("tally#[constructor]counter") value_or_message *construct_counter(int32_t start) {
    static value_or_message result;
    result.is_err = start < 0;
    if (start < 0) {
        result.message = (string){"negative", strlen("negative")};
        return &result;
    }
    int32_t *counter = malloc(sizeof *counter);
    *counter = start;
    counters++;
    result.value = new_counter(counter);
    return &result;
}

EXPORT("tally#[method]counter.next") int32_t next(int32_t *counter) {
    return ++*counter;
}

EXPORT("tally#[dtor]counter") void drop_counter(int32_t *counter) {
    counters--;
    free(counter);
}

// Uses the resource, because Wasmtime can't call its functions from the command line.
EXPORT("next-two") value_or_message *next_two(int32_t start) {
    value_or_message *result = construct_counter(start);
    if (result->is_err) return result;
    const int32_t handle = result->value;
    next(counter_of(handle));
    result->value = next(counter_of(handle));
    // This calls the destructor.
    if (counters != 1) abort();
    drop_handle(handle);
    if (counters != 0) abort();
    return result;
}

#ifdef COMMAND
int main(void) { puts("main"); }
#endif
#endif
