__asm__(".section .custom_section.joined,\"\",@\n"
        ".ascii \"same_group;\"\n");
__asm__(".section .custom_section.group,\"G\",@,group,comdat\n"
        ".ascii \"same_group;\"\n");
__asm__(".section .custom_section.group_of_data,\"G\",@,group_of_data,comdat\n"
        ".ascii \"same_group;\"\n");
// The linkers align this section, because `llvm-cov` needs that.
__asm__(".section .custom_section.__llvm_covfun,\"\",@\n"
        ".ascii \"same_group;\"\n");
