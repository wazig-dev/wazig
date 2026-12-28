;; Reads the variable of export_got.zig through the global that holds its address.
(module
  (import "data" "memory" (memory 1))
  (import "data" "variable" (global $variable i32))
  (import "data" "get_other" (func $get_other (result i32)))
  (func (export "check") (result i32)
    (i32.add
      (i32.mul (i32.load (global.get $variable)) (i32.const 10))
      (call $get_other))))
