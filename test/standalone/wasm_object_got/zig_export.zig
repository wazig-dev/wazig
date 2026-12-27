export var ext_d: i32 = 7;

extern fn get_ext_d() i32;

pub fn main() u8 {
    return if (get_ext_d() == 7) 0 else 1;
}
