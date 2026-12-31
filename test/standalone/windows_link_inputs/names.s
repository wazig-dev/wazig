// LLVM writes the names of a section and its function only once, because one is the end of the other.
.macro function name
.section .text$\name\@, "xr"
.globl \name\@
\name\@: ret
.endm

.macro long part
function \part\part\part\part\part\part\part\part\part\part
.endm

.rept 4000
long the_linker_needs_memory_for_this_name_
.endr
