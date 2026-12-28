#ifdef OWN_SCALE
// Loses against that of remainder.c.
__attribute__((weak)) double scale(double x) { return x; }
#else
double scale(double x);
#endif

double fmod(double x, double y) { return scale(x) + y; }
