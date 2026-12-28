threadlocal var counter: u32 = 0;

pub fn main() void {
    const ptr: *volatile u32 = &counter;
    ptr.* += 1;
}
