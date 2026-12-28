extern _Thread_local int counter;
#ifdef OTHER_TLS
_Thread_local int other = 3;
#else
static const int other = 3;
#endif

__attribute__((export_name("check"))) int check(void) {
    counter += 1;
    return counter * 10 + other;
}
