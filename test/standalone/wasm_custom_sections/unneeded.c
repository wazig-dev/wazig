__asm__(".section .custom_section.joined,\"\",@\n"
        ".ascii \"unneeded;\"\n");
__asm__(".section .custom_section.unneeded,\"\",@\n"
        ".ascii \"unneeded;\"\n");

void unneeded(void) {}
