extern "c" fn printf([*:0]const u8, ...) c_int;

const Function = *const fn () callconv(.c) void;
export const with_101: Function linksection(".init_array.101") = &print("101 ");
export const without_priority: Function linksection(".init_array") = &print("zig ");
export var with_104: Function linksection(".init_array.104") = &print("104 ");
export const destructor: Function linksection(".fini_array") = &print("end\n");

fn print(comptime text: [*:0]const u8) fn () callconv(.c) void {
    return struct {
        fn function() callconv(.c) void {
            _ = printf(text);
        }
    }.function;
}

pub fn main() void {
    print("main ")();
}
