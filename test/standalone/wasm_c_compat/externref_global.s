    .globaltype reference, externref

    .section .text.is_null,"",@
    .globl is_null
    .type is_null, @function
is_null:
    .functype is_null () -> (i32)
    global.get reference
    global.set reference
    global.get reference
    ref.is_null
    end_function

    .section .data.reference,"",@
reference:
