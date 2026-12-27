    .functype tls_address () -> (i32)

    .section .text.tls_address,"",@
    .globl tls_address
    .type tls_address,@function
tls_address:
    .functype tls_address () -> (i32)
    global.get tls_value@GOT
    end_function
