(module
  (import "program" "__stack_pointer" (global $stack (mut i32)))
  (import "program" "__heap_base" (global i32))
  (func (export "stack") (result i32) global.get $stack)
)
