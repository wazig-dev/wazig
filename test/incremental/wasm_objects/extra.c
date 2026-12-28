// wazig cc -target wasm32-wasi -O1 -g0 -c extra.c && wazig ar rcs lib.a extra.o
int extra(void) {
    return 100;
}
