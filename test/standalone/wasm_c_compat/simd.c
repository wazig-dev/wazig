#include <wasm_simd128.h>

int add_lanes(int x) {
    v128_t v = wasm_i32x4_add(wasm_i32x4_splat(x), wasm_i32x4_make(1, 2, 3, 4));
    return wasm_i32x4_extract_lane(v, 0) + wasm_i32x4_extract_lane(v, 3);
}
