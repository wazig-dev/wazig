#include <setjmp.h>

static jmp_buf buf;
extern void might_longjmp(jmp_buf);

int use_setjmp(void) {
    int result = setjmp(buf);
    if (result == 0) might_longjmp(buf);
    return result;
}
