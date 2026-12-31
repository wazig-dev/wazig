#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define IMPORT(module, name) __attribute__((import_module(module), import_name(name)))
#define EXPORT(name) __attribute__((export_name(name)))

typedef struct { int32_t x, y; } point;
typedef struct { char *ptr; size_t len; } string;

#ifdef IMPORTER
IMPORT("$root", "[constructor]log") void new_log(const char *name, size_t len, void *result);
IMPORT("$root", "[method]log.write") void write_log(int32_t log, int32_t x, int32_t y);
IMPORT("$root", "[resource-drop]log") void drop_log(int32_t log);
IMPORT("$root", "add") void add(int32_t x, int32_t y, int32_t log, void *result);
IMPORT("$root", "count") int32_t count(const void *words, size_t len, int32_t limit0, int32_t limit1);
IMPORT("other", "move") void move(int32_t x, int32_t y, point *result);
IMPORT("second-shapes", "center") void center(const point *points, size_t len, point *result);

EXPORT("run") void run(void) {
    struct { uint8_t is_err; int32_t log; size_t len; } made;
    new_log("log", 3, &made);
    if (made.is_err) abort();
    point p;
    move(1, 2, &p);
    center(&p, 1, &p);
    write_log(made.log, p.x, p.y);
    drop_log(made.log);
    add(p.x, p.y, made.log, &made);
    struct { string name; uint32_t count; } words[] = {{{"word", 4}, 1}};
    if (count(words, 1, 2, 3)) abort();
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

EXPORT("tally#[constructor]counter") void *construct_counter(int32_t start) {
    static struct { uint8_t is_err; union { int32_t counter; string message; }; } result;
    result.is_err = start < 0;
    if (start < 0) {
        result.message = (string){"negative", strlen("negative")};
        return &result;
    }
    int32_t *counter = malloc(sizeof *counter);
    *counter = start;
    result.counter = new_counter(counter);
    return &result;
}

EXPORT("tally#[method]counter.next") int32_t next(int32_t *counter) {
    return ++*counter;
}

EXPORT("tally#[dtor]counter") void drop_counter(int32_t *counter) {
    free(counter);
}
#endif
