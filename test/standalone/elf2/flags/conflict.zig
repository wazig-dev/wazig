//! A variable can't be in a section with code.

var variable: u32 linksection(".text") = 1;

pub fn main() void {
    @as(*volatile u32, &variable).* += 1;
}
