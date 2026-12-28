// wazig cc -target x86_64-linux-none -O1 -g0 -c b.c
int add(int x);
static const int numbers[] = {3, 30, 300};
const int *volatile pointer = numbers;
int value(void) {
    return pointer[0] * add(3);
}
