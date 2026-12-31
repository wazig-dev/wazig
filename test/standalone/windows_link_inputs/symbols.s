// The linker reserves memory for the symbols of an object before it adds them. A weak symbol needs two.
.macro weak
.weak weak\@
weak\@: .long \@
.endm

.macro local
local\@: .long \@
.endm

.data
.rept 4000
weak
.endr
.rept 2000
local
.endr
.globl last_symbols
last_symbols: .quad weak3999, local5999
