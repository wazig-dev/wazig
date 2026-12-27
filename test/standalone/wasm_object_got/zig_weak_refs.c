extern int g_missing(void) __attribute__((weak));
extern int d_missing __attribute__((weak));

int weak_values(void) {
    return (g_missing ? g_missing() : -1000) + (&d_missing ? d_missing : -1000);
}
