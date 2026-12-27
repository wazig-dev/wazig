	.tagtype	test_tag i32
	.text
	.globl	use
	.type	use,@function
use:
	.functype	use () -> ()
	i32.const	1
	throw	test_tag
	end_function
