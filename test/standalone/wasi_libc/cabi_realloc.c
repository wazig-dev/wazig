// The program has its own function for the memory of results. Only its export name is `cabi_realloc`, as
// that of the function of libc.
#include <stdio.h>
#include <stdlib.h>

static int call_count;

__attribute__((export_name("cabi_realloc")))
void *allocate_result(void *ptr, size_t old_size, size_t alignment, size_t size) {
    (void)old_size;
    (void)alignment;
    call_count++;
    return realloc(ptr, size);
}

int main(int argc, char **argv) {
    // The arguments are such a result.
    puts(argc == 2 && argv[1][0] == 'x' && call_count != 0 ? "ok" : "failed");
    return 0;
}