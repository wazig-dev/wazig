// wazig cc -target x86_64-linux-none -O1 -g0 -c a.c
int add(int x);
int value(void) {
    return 2 * add(1);
}
