extern fn other_address() *c_int;
extern fn get_host_value() c_int;

export var variable: c_int = 5;

export fn get_other() c_int {
    return other_address().* + get_host_value();
}
