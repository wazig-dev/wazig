;; Does what a dynamic linker does after it has instantiated `program`.
(module
  (import "program" "memory" (memory 0))
  (import "program" "__wasm_apply_data_relocs" (func $apply_data_relocs))
  (import "program" "sum" (func $sum (result i32)))
  (data (i32.const 0x100) "\03\00\00\00\04\00\00\00")
  (func (export "check") (result i32) (call $apply_data_relocs) (call $sum))
)
