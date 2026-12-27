int call_hooks(void);
int call_dummy(void);
int read_constructor_result(void);

int main(void) {
    return call_hooks() != 2 || call_dummy() != 0 || read_constructor_result() != 2;
}
