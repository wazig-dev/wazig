int callee(int x);

int value(void) { return callee(5); }
int data = 6;
