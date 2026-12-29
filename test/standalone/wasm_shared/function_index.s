    .globaltype __memory_base, i32, immutable

    .section .text.other,"",@
other:
    .functype other () -> ()
    i32.const 123456
    drop
    end_function

    .section .text.get_index,"",@
    .globl get_index
    .type get_index, @function
get_index:
    .functype get_index () -> (i32)
    global.get __memory_base
    i32.const index@MBREL
    i32.add
    i32.load 0
    end_function

    .section .data.index,"",@
index:
    .int32 0
    .size index, 4
    .reloc index, R_WASM_FUNCTION_INDEX_I32, other

    .no_dead_strip index
