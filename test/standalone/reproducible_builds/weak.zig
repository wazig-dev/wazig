extern fn definition() c_int;

pub fn main() u8 {
    return @intCast(definition());
}
