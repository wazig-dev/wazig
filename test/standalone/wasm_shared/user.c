extern int counter;
int twice(int x);

int *pointer = &counter;

__attribute__((visibility("default"))) int use(int x) { return *pointer + twice(x); }
