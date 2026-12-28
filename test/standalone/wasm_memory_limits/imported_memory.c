volatile int seven = 7;
volatile int zeros[1000];

int sum(void) {
    int result = seven;
    for (int i = 0; i < 1000; i += 1) result |= zeros[i];
    return result;
}
