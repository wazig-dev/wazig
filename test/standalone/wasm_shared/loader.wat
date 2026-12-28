;; Does what a dynamic linker does after it has instantiated `library`.
(module
  (import "env" "__memory_base" (global $memory_base i32))
  (import "env" "__indirect_function_table" (table 32 funcref))
  (import "env" "host_function" (func $host_function (param i32) (result i32)))
  (import "GOT.mem" "counter" (global $got_counter (mut i32)))
  (import "GOT.mem" "zeros" (global $got_zeros (mut i32)))
  (import "library" "counter" (global $counter i32))
  (import "library" "zeros" (global $zeros i32))
  (import "library" "twice" (func $twice (param i32) (result i32)))
  (import "library" "run" (func $run (param i32) (result i32)))
  (import "library" "__wasm_apply_data_relocs" (func $apply_data_relocs))
  (import "library" "__wasm_call_ctors" (func $call_ctors))

  (elem (i32.const 30) func $twice $host_function)

  (func (export "sum") (result i32)
    (global.set $got_counter (i32.add (global.get $memory_base) (global.get $counter)))
    (global.set $got_zeros (i32.add (global.get $memory_base) (global.get $zeros)))
    (call $apply_data_relocs)
    (call $call_ctors)
    ;; The second call sees what the first one stored in `zeros`.
    (i32.add
      (i32.mul (call $run (i32.const 7)) (i32.const 2))
      (call $run (i32.const 7))))
)
