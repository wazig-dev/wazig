const Values = extern struct { values: [16]i32 };

export fn copy_once(p: *volatile Values) i32 {
    const copy = p.*;
    return readTwice(&copy);
}

noinline fn readTwice(v: *const Values) i32 {
    return if (v.values[0] > 10) v.values[0] *% v.values[3] else v.values[1];
}
