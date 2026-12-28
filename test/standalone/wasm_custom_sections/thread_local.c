_Thread_local int first = 1;
_Thread_local int second = 2;

__attribute__((export_name("get"))) int get(void) {
    return first * second;
}

__asm__(".section .custom_section.thread_local,\"\",@\n"
        ".int32 second\n");
