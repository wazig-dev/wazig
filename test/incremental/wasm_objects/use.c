// wazig cc -target wasm32-wasi -O1 -g0 -c use.c
extern int v;
int f(void);

int get_v(void) {
    return v;
}

int call_f(void) {
    return f();
}
