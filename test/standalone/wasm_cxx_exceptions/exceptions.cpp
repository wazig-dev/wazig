extern void might_throw();

int catches_exception() {
    try {
        might_throw();
        return 0;
    } catch (...) {
        return 1;
    }
}
