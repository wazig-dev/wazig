;; What every module needs from a dynamic linker.
(module
  (memory (export "memory") 2)
  (global (export "__memory_base") i32 (i32.const 0x4000))
  (global (export "__table_base") i32 (i32.const 8))
  (global (export "__stack_pointer") (mut i32) (i32.const 0x4000))
)
