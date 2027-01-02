// Clang needs much longer for this file than for `second.c`.
#define F1(a) int a(int x) { for (int i = 0; i < x; i++) x += i ^ (x >> 3); return x; }
#define F8(a) F1(a##0) F1(a##1) F1(a##2) F1(a##3) F1(a##4) F1(a##5) F1(a##6) F1(a##7)
#define F64(a) F8(a##0) F8(a##1) F8(a##2) F8(a##3) F8(a##4) F8(a##5) F8(a##6) F8(a##7)
#define F512(a) F64(a##0) F64(a##1) F64(a##2) F64(a##3) F64(a##4) F64(a##5) F64(a##6) F64(a##7)
F512(a) F512(b) F512(c) F512(d)

__attribute__((weak)) int definition(void) { return 1; }
