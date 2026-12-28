__asm__(".section .custom_section.joined,\"\",@\n"
        ".ascii \"main;\"\n");
__asm__(".section .custom_section.group,\"G\",@,group,comdat\n"
        ".ascii \"main;\"\n");
// same_group.c has a section in this group too.
__asm__(".section .data.in_group,\"G\",@,group_of_data,comdat\n"
        ".type in_group,@object\n"
        ".size in_group, 4\n"
        "in_group:\n"
        ".int32 1\n");
__asm__(".section .custom_section.__llvm_covfun,\"\",@\n"
        ".ascii \"main;\"\n");

int needed(void);

__attribute__((export_name("run"))) int run(void) {
    return needed();
}

// The linker removes this function, but it still links a member of the library. wit-bindgen uses
// that to link the metadata of a component.
void only_metadata(void);
void link_metadata(void) {
    only_metadata();
}
