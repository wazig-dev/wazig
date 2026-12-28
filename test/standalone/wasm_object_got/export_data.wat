;; Reads the variables of export_data.c through the globals that hold their addresses.
(module
  (import "data" "memory" (memory 1))
  (import "data" "variable" (global $variable i32))
  (import "data" "constant" (global $constant i32))
  (import "data" "zero" (global $zero i32))
  (import "data" "__data_end" (global $data_end i32))
  (import "data" "zero_address" (func $zero_address (result i32)))
  (func (export "check") (result i32)
    (if (i32.ne (global.get $zero) (call $zero_address)) (then (return (i32.const 1))))
    (if (i32.le_u (global.get $data_end) (global.get $zero)) (then (return (i32.const 2))))
    (i32.add
      (i32.mul (i32.load (global.get $variable)) (i32.const 10))
      (i32.load (global.get $constant)))))
