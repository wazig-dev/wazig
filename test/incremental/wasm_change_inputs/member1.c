// wazig cc -target wasm32-wasi -O1 -g0 -c member1.c && wazig ar rcs lib1.a member1.o
int member(void) {
    return 100;
}
