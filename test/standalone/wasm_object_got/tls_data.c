_Thread_local int tls_value = 7;

int *tls_address(void);
extern void __wasm_init_tls(void *);

static _Alignas(16) char block_of_other_thread[1024];

// In one function, the compiler gets the address of a thread-local variable only once.
__attribute__((noinline)) static int address_is_right(void) { return tls_address() == &tls_value; }

__attribute__((export_name("check"))) int check(void) {
    if (!address_is_right()) return 1;
    *tls_address() = 8;
    __wasm_init_tls(block_of_other_thread);
    if (!address_is_right()) return 2;
    return *tls_address();
}
