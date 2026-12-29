;; What a dynamic linker provides to a 64-bit module.
(module
  (memory (export "memory") i64 2)
  (table (export "__indirect_function_table") i64 32 funcref)
  (global (export "__memory_base") i64 (i64.const 0x4000))
  (global (export "__table_base") i64 (i64.const 8))
  (global (export "__stack_pointer") (mut i64) (i64.const 0x4000))
)
