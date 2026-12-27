extern int g_missing(void) __attribute__((weak));
extern int d_missing __attribute__((weak));

__attribute__((export_name("weak_use"))) int weak_use(void) {
    return (g_missing ? g_missing() : 0) + (&d_missing ? d_missing : 0);
}
