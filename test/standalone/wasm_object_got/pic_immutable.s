    .globaltype __memory_base, i32, immutable
    .functype immutable_pic_value () -> (i32)

    .section .text.immutable_pic_value,"",@
    .hidden immutable_pic_value
    .globl immutable_pic_value
    .type immutable_pic_value,@function
immutable_pic_value:
    .functype immutable_pic_value () -> (i32)
    global.get __memory_base
    i32.const value@MBREL
    i32.add
    i32.load 0
    end_function

    .type value,@object
    .section .data.value,"",@
    .p2align 2
value:
    .int32 29
    .size value, 4
