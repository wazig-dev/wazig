#include <stdint.h>
#include <stdio.h>

__attribute__((export_name("wasi:cli/run@" WASI_VERSION "#run")))
int32_t run(void) {
    // On Preview 2, `puts` does not need another interface of `wasi:cli`.
    if (fopen("/missing", "r")) return 1;
    puts("ok");
    return fflush(stdout) != 0;
}
