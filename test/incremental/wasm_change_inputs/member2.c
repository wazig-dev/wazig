// wazig cc -target wasm32-wasi -O1 -g0 -c member2.c && wazig ar rcs lib2.a member2.o
static int result = 199;
int member(void) {
    return ++result;
}
