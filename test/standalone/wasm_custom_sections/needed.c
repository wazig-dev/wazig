__asm__(".section .custom_section.joined,\"\",@\n"
        ".ascii \"needed;\"\n");
// main.c has a section in this group too.
__asm__(".section .data.in_other_group,\"G\",@,group,comdat\n"
        ".type in_other_group,@object\n"
        ".size in_other_group, 4\n"
        "in_other_group:\n"
        ".int32 1\n");

int needed(void) {
    return 1;
}
