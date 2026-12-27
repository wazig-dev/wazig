	.tagtype	test_tag i64
	.section	.text.use64,"",@
	.globl	use64
	.type	use64,@function
use64:
	.functype	use64 () -> ()
	i64.const	1
	throw	test_tag
	end_function

# LLVM rejects the label of a tag in a section with code.
	.section	.data.test_tag,"",@
	.weak	test_tag
test_tag:
