	.tagtype	missing_tag i32
	.text
	.globl	throw_missing
	.type	throw_missing,@function
throw_missing:
	.functype	throw_missing () -> ()
	i32.const	0
	throw	missing_tag
	end_function
