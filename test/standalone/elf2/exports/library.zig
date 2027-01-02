//! Nothing in the library uses what it exports.

extern fn fromProgram() c_int;

export fn zigFunction() c_int {
    return fromProgram() + 1;
}
export var zig_variable: c_int = 2;
