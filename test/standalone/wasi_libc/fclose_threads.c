// `fclose` in a thread that ends before other threads use the same stream or the same memory.
#include <malloc.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// `exit` would wait for a stream that is still locked.
#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #ok); \
            _Exit(1); \
        } \
    } while (0)

static unsigned char *memory;
static size_t memory_size;

static void *close_streams(void *arg) {
    CHECK(fclose(stdin) == 0);

    // At its end, a thread writes to the streams that it has locked. This one is gone, and its memory is used again.
    static char *text;
    static size_t text_size;
    FILE *file = open_memstream(&text, &text_size);
    CHECK(file != NULL);
    flockfile(file);
    memory_size = malloc_usable_size(file);
    CHECK(fclose(file) == 0);
    memory = malloc(memory_size);
    CHECK(memory == (void *)file);
    memset(memory, 0, memory_size);
    return NULL;
}

int main(void) {
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, close_streams, NULL) == 0 && pthread_join(thread, NULL) == 0);
    for (size_t i = 0; i < memory_size; i++) CHECK(memory[i] == 0);
    // If the thread had not unlocked the stream, `fgetc` and `exit` would wait forever.
    CHECK(ftrylockfile(stdin) == 0);
    funlockfile(stdin);
    CHECK(fgetc(stdin) == EOF);
    puts("ok");
    return 0;
}
