int shared[1000];
int big(void) {
    shared[999] += 1000;
    return shared[999];
}
