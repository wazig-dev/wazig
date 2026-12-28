// wazig cc -target wasm32-wasi -O1 -g0 -c thin1.c && cp thin1.o t.o && wazig ar rcsT thin.a t.o
int thin_member(void) {
    return 7;
}
