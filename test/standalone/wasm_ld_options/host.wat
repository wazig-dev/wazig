(module
  (memory (export "linear") 20)
  (func (export "missing") (param i32) (result i32) (i32.add (local.get 0) (i32.const 1)))
)
