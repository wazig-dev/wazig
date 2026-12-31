// With soft float on x86_64, `va_arg` uses a macro of the compiler, which also has to work in C++.
#include <stdarg.h>

template <class A, class B> struct Pair {
    A a;
    B b;
};

template <class T> static T next(va_list *list) {
    return va_arg(*list, T);
}

static bool read(int count, ...) {
    va_list list;
    va_start(list, count);
    bool ok = va_arg(list, double) == 1 && va_arg(list, const double) == 2 && va_arg(list, int) == 3;
    Pair<int, int> pair = __builtin_va_arg(list, Pair<int, int>);
    ok = ok && pair.a == 4 && pair.b == 5;
    ok = ok && next<double>(&list) == 6 && next<const long double>(&list) == 7;
    va_end(list);
    return ok;
}

extern "C" bool variadic_cpp(void) {
    return read(7, 1.0, 2.0, 3, Pair<int, int>{4, 5}, 6.0, 7.0L);
}
