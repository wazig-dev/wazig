// wazig cc -target x86_64-linux-none -O1 -g0 -fcommon -c foo.c bar.c hook.c small.c big.c twin.c unused.c
// wazig ar rcsD lib.a foo.o bar.o hook.o small.o big.o twin.o unused.o
int foo(void) {
    return 1;
}
int fooToo(void) {
    return 10;
}