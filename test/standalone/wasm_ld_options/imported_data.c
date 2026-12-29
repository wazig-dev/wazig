extern int host_data[2];

int *volatile pointer = &host_data[1];

__attribute__((export_name("sum"))) int sum(void) {
#ifdef ONLY_POINTERS
    return pointer[0] + pointer[-1];
#else
    return *pointer + *(volatile int *)host_data;
#endif
}
