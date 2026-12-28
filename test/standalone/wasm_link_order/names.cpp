namespace app {
struct Point {
    int x;
};

__attribute__((noinline)) int length(const Point &point, unsigned count) {
    if (point.x == 0) __builtin_trap();
    return point.x * (int)count;
}
}

extern "C" int run() {
    volatile int x = 0;
    app::Point point{x};
    return app::length(point, 2);
}
