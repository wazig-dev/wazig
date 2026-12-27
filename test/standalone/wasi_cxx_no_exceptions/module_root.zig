const child = @import("child");

extern fn run_child() void;

pub fn main() void {
    _ = child.marker;
    run_child();
}
