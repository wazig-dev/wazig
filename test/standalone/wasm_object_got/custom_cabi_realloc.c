#include <stdio.h>
#include <stdlib.h>

__attribute__((export_name("cabi_realloc")))
void *my_realloc(void *ptr, size_t old_size, size_t alignment, size_t new_size) {
    (void)old_size;
    (void)alignment;
    return realloc(ptr, new_size);
}

int main(void) {
    puts("custom cabi_realloc");
}
