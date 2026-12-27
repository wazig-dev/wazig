extern fn throw_missing() void;

export fn entry() void {
    throw_missing();
}
