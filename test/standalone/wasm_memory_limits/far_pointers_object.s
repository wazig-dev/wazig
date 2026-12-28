    .globl asm_past
    .type asm_past,@function
asm_past:
    .functype asm_past () -> (i64)
    i64.const data+5368709120
    end_function

    .globl asm_before
    .type asm_before,@function
asm_before:
    .functype asm_before () -> (i64)
    i64.const data-5368709120
    end_function

    .section .data.asm_past_pointer,"",@
    .globl asm_past_pointer
    .p2align 3
asm_past_pointer:
    .int64 data+5368709120
    .size asm_past_pointer, 8

    .section .data.asm_before_pointer,"",@
    .globl asm_before_pointer
    .p2align 3
asm_before_pointer:
    .int64 data-5368709120
    .size asm_before_pointer, 8
