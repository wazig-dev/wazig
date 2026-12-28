;; What a dynamic linker provides to the one module that it loads.
(module
  (memory (export "memory") 2)
  (table (export "__indirect_function_table") 32 funcref)
  (global (export "__memory_base") i32 (i32.const 0x4000))
  (global (export "__table_base") i32 (i32.const 8))
  (global (export "__stack_pointer") (mut i32) (i32.const 0x4000))

  (func (export "host_function") (param i32) (result i32)
    (i32.mul (local.get 0) (i32.const 5)))

  (data (i32.const 0x100) "\e8\03\00\00") ;; host_data = 1000
  ;; The dynamic linker does not have to provide memory with zeros.
  (func $dirty (memory.fill (i32.const 0x4000) (i32.const 0xaa) (i32.const 0x4000)))
  (start $dirty)
)
