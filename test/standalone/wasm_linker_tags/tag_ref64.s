	.tagtype	test_tag i64
	.text
	.globl	use
	.type	use,@function
use:
	.functype	use () -> ()
	i64.const	1
	throw	test_tag
	end_function
