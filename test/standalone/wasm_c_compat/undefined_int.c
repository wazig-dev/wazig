int undefined_function(int x);
void other(void);

int main(int argc, char **argv) {
    other();
    return undefined_function(argc);
}
