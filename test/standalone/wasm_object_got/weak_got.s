    .functype target () -> (i32)
    .functype get_target () -> (i32)

    .section .text.target,"",@
    .weak target
    .type target,@function
target:
    .functype target () -> (i32)
    i32.const 1
    end_function

    .section .text.get_target,"",@
    .globl get_target
    .type get_target,@function
get_target:
    .functype get_target () -> (i32)
    global.get target@GOT
    end_function
