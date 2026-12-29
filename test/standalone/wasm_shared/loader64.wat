(module
  (import "library" "__wasm_apply_data_relocs" (func $apply_data_relocs))
  (import "library" "get" (func $get (result i32)))
  (func (export "check") (result i32) (call $apply_data_relocs) (call $get))
)
