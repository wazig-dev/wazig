int missing(int x);
extern int missing_variable;

__attribute__((export_name("call"))) int call(void) { return missing(4); }
__attribute__((export_name("addresses"))) int addresses(void) {
    int (*volatile function)(int) = missing;
    int *volatile variable = &missing_variable;
    return (function == 0) * 10 + (variable == 0);
}
