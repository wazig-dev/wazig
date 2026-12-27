export var selected_data: i32 = 9;

extern fn read_definer() callconv(.c) c_int;
extern fn read_pointer() callconv(.c) c_int;
extern fn read_user() callconv(.c) c_int;

pub fn main() u8 {
    return if (read_definer() == 9 and read_pointer() == 9 and read_user() == 9) 0 else 1;
}
