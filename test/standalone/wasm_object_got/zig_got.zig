export var zig_data: i32 = 5;

extern fn get() i32;

pub fn main() u8 {
    return if (get() == 7 and zig_data == 5) 0 else 1;
}
