;; Addresses of variables, which the loader sets.
(module
  (global (export "counter") (mut i32) (i32.const 0))
  (global (export "zeros") (mut i32) (i32.const 0))
  (global (export "host_data") (mut i32) (i32.const 0x100))
  (global (export "missing") (mut i32) (i32.const 0))
)
