;; Addresses of variables, which a dynamic linker provides.
(module
  (global (export "host_data") (mut i32) (i32.const 0x100))
)
