namespace app {
int missing(const char *text, unsigned long len);
}

extern "C" __attribute__((export_name("run"))) int run() {
    return app::missing("text", 4);
}
