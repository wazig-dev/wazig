// Calls functions of 84 types.
template <int left, class... T> struct Calls {
    static int run(void *f) {
        return Calls<left - 1, T..., int>::run(f) + Calls<left - 1, T..., long long>::run(f) +
               Calls<left - 1, T..., float>::run(f) + Calls<left - 1, T..., double>::run(f);
    }
};

template <class... T> struct Calls<0, T...> {
    static int run(void *f) { return reinterpret_cast<int (*)(T...)>(f)(T()...); }
};

int call_many_types(void *f) {
    return Calls<1>::run(f) + Calls<2>::run(f) + Calls<3>::run(f);
}