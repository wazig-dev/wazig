    .globaltype __memory_base, i64, immutable

    .section .text.get,"",@
    .globl get
    .type get, @function
get:
    .functype get () -> (i32)
    global.get __memory_base
    i64.const address@MBREL
    i64.add
    i64.load32_u 0
    i32.load 0
    end_function

    .section .data.address,"",@
address:
    .int32 values+4
    .size address, 4

    .section .data.values,"",@
values:
    .int32 1
    .int32 7
    .size values, 8
