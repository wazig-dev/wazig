#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            printf("%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #ok, errno); \
            return 1; \
        } \
    } while (0)

// The input is "zig 1", which Zig code reads, "c 2", "word 3\n", and many dots.
int testStdin(void) {
    char buffer[8] = {0};
    struct pollfd input = {.fd = STDIN_FILENO, .events = POLLIN};
    CHECK(poll(&input, 1, -1) == 1 && input.revents == POLLIN);
    for (int i = 0; i < 3; i++) CHECK(read(STDIN_FILENO, buffer + i, 1) == 1);
    CHECK(strcmp(buffer, "c 2") == 0);

    int number;
    CHECK(scanf("%7s %d", buffer, &number) == 2 && strcmp(buffer, "word") == 0 && number == 3);
    CHECK(getchar() == '\n');
    int dots = 0;
    for (int c; (c = getchar()) != EOF; dots++) CHECK(c == '.');
    CHECK(dots == 10000 && feof(stdin) && !ferror(stdin));
    CHECK(read(STDIN_FILENO, buffer, 1) == 0);
    return 0;
}
