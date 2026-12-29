// Symbols that have an import name come from the host.

    .globaltype counter, i32, immutable
    .import_module counter, host
    .import_name counter, start

    .tabletype functions, funcref
    .import_module functions, host
    .import_name functions, table

    .section .text.run,"",@
    .globl run
    .type run,@function
run:
    .functype run () -> (i32)
    global.get counter
    table.size functions
    i32.add
    end_function
