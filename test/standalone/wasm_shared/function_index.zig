extern fn get_index() u32;

export fn next_index() u32 {
    return get_index() + 1;
}
