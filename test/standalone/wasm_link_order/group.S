// Several files have this COMDAT group. Its symbols are strong, so the output can only have one copy.

    .functype count () -> ()
    .functype elsewhere () -> ()
#ifdef NEEDS
    .functype NEEDS () -> (i32)
#endif

    .section .text.pick,"G",@,group,comdat
    .globl pick
    .type pick,@function
pick:
    .functype pick () -> (i32)
    i32.const 0
    i32.load pick_value
    end_function

    .section .data.pick_value,"G",@,group,comdat
    .globl pick_value
    .p2align 2
pick_value:
    .int32 VALUE
    .ascii COPY
    .size pick_value, 10

    .section .text.construct,"G",@,group,comdat
    .type construct,@function
construct:
    .functype construct () -> ()
    call count
    end_function

    .section .text.CALLER,"",@
    .globl CALLER
    .type CALLER,@function
CALLER:
    .functype CALLER () -> (i32)
#ifdef NEEDS
    call NEEDS
    drop
#endif
    call pick
    end_function

// The second constructor is in another file.
    .section .init_array.200,"",@
    .p2align 2
    .int32 construct
    .int32 elsewhere
