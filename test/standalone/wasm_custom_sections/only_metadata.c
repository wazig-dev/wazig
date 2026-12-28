__asm__(".section .custom_section.joined,\"\",@\n"
        ".ascii \"only_metadata;\"\n");

void only_metadata(void) {}
