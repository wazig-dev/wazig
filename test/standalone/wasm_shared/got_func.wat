;; Indexes of functions in the table, which the loader sets.
(module
  (global (export "twice") (mut i32) (i32.const 30))
  (global (export "host_function") (mut i32) (i32.const 31))
)
