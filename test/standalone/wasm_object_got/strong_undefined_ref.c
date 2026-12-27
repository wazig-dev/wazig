extern int g_missing(void);
extern int d_missing;

__attribute__((export_name("strong_use"))) int strong_use(void) {
    return g_missing() + d_missing;
}
