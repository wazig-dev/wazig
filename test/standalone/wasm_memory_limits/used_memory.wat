;; A memory that is not empty when the program starts.
(module
  (memory (export "memory") 32)
  (func $fill (local $address i32)
    (loop $next
      (i32.store (local.get $address) (i32.const -1))
      (local.set $address (i32.add (local.get $address) (i32.const 4)))
      (br_if $next (i32.lt_u (local.get $address) (i32.const 2097152)))))
  (start $fill))
