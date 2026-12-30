void callFromC(void (*callback)(void)) {
    callback();
}
