export fn unaligned(p: *f80) void {
    @atomicStore(f80, p, 1, .seq_cst);
}
export fn aligned(p: *align(16) f80) void {
    @atomicStore(f80, p, 1, .seq_cst);
}

// error
// target=aarch64-linux
//
// :2:23: error: expected type '*align(16) f80', found '*f80'
// :2:23: note: pointer alignment '8' cannot cast into pointer alignment '16'
