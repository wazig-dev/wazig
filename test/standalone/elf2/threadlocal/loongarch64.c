// The high bits of an offset with bit 11 are different from those of the instruction which adds them.
_Thread_local struct {
    char other[0x900];
    int number;
} variable = {.number = 5};

int *address(void) {
    return &variable.number;
}

void _start(void) {
    address();
}
