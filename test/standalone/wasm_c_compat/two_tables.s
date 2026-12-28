    .tabletype other_table, funcref
    .tabletype __indirect_function_table, funcref

    .type seven, @function
seven:
    .functype seven () -> (i32)
    i32.const 7
    end_function

    .globl call
    .type call, @function
call:
    .functype call () -> (i32)
    i32.const 0
    table.get other_table
    drop
    i32.const seven
    call_indirect __indirect_function_table, () -> (i32)
    end_function
