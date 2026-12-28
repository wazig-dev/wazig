;; The globals of thread-local variables hold offsets in the block of a thread.
(module
  (import "data" "first" (global $first i32))
  (import "data" "second" (global $second i32))
  (import "data" "second_offset" (func $second_offset (result i32)))
  (func (export "check") (result i32)
    (i32.and
      (i32.ne (global.get $first) (global.get $second))
      (i32.eq (global.get $second) (call $second_offset)))))
