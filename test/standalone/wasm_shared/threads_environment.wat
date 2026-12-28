(module
  (memory (export "memory") 2 65536 shared)
  (table (export "__indirect_function_table") 32 funcref)
  (global (export "__memory_base") i32 (i32.const 0x4000))
  (global (export "__table_base") i32 (i32.const 8))
  (global (export "__stack_pointer") (mut i32) (i32.const 0x4000))
)
