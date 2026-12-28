	.section .data.pointer,"",@
	.globl pointer
pointer:
	.int32 target-pointer
	.size pointer, 4

	.section .data.target,"",@
	.globl target
target:
	.int32 9
	.size target, 4
