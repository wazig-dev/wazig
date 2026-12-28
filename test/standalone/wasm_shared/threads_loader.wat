;; Each thread has an instance of the library, and all have the same memory.
(module
  (import "main" "__wasm_apply_data_relocs" (func $apply_data_relocs))
  (import "main" "__wasm_init_tls" (func $main_init_tls (param i32)))
  (import "main" "next" (func $main_next (result i32)))
  (import "thread" "__wasm_init_tls" (func $thread_init_tls (param i32)))
  (import "thread" "next" (func $thread_next (result i32)))

  (func (export "check") (result i32)
    (call $apply_data_relocs)
    (call $main_init_tls (i32.const 0x100))
    (call $thread_init_tls (i32.const 0x200))
    (i32.eq (call $main_next) (i32.const 104111))
    (i32.eq (call $thread_next) (i32.const 204121))
    (i32.eq (call $main_next) (i32.const 305132))
    (i32.and)
    (i32.and))
)
