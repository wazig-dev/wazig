// wit-bindgen numbers what a stream or future contains before itself. In one component, only streams
// and futures of numbers can be read and written, so these are not the outer ones.
#include <stddef.h>
#include <stdint.h>

#define FUTURES "[export]test:nested-futures/futures"
#define IMPORT(module, name) __attribute__((import_module(module), import_name(name)))

IMPORT(FUTURES, "[future-new-0]nested") uint64_t new_u8(void);
IMPORT(FUTURES, "[async-lower][future-write-0]nested") uint32_t write_u8(uint32_t, const uint8_t *);
IMPORT(FUTURES, "[async-lower][future-read-0]nested") uint32_t read_u8(uint32_t, uint8_t *);
IMPORT(FUTURES, "[future-new-1]nested") uint64_t new_nested(void);
IMPORT(FUTURES, "[future-drop-readable-1]nested") void drop_nested(uint32_t);
IMPORT(FUTURES, "[future-drop-readable-0]in-record") void drop_u8(uint32_t);
IMPORT(FUTURES, "[stream-new-1]in-record") uint64_t new_u16(void);
IMPORT(FUTURES, "[async-lower][stream-write-1]in-record") size_t write_u16(uint32_t, const uint16_t *, size_t);
IMPORT(FUTURES, "[async-lower][stream-read-1]in-record") size_t read_u16(uint32_t, uint16_t *, size_t);
IMPORT(FUTURES, "[stream-drop-readable-1]in-record") void drop_u16(uint32_t);
IMPORT(FUTURES, "[stream-new-2]in-record") uint64_t new_pairs(void);
IMPORT(FUTURES, "[stream-drop-readable-2]in-record") void drop_pairs(uint32_t);
IMPORT(FUTURES, "[stream-drop-writable-2]in-record") void drop_writable_pairs(uint32_t);
// Bindings import these from `$root` for a stream without a type.
IMPORT("$root", "[stream-new-unit]") uint64_t new_unit(void);
IMPORT("$root", "[async-lower][stream-write-unit]") size_t write_unit(uint32_t, const void *, size_t);
IMPORT("$root", "[async-lower][stream-read-unit]") size_t read_unit(uint32_t, void *, size_t);
IMPORT("$root", "[stream-cancel-write-unit]") uint32_t cancel_write_unit(uint32_t);
IMPORT("$root", "[stream-drop-readable-unit]") void drop_unit(uint32_t);
IMPORT("$root", "[stream-drop-writable-unit]") void drop_writable_unit(uint32_t);

__attribute__((export_name("test:nested-futures/futures#nested"))) void nested(uint32_t x) { (void)x; }
__attribute__((export_name("test:nested-futures/futures#in-record"))) void in_record(uint32_t x) { (void)x; }

#define BLOCKED ((uint32_t)-1)

__attribute__((export_name("test"))) uint32_t test(void) {
    const uint64_t u8 = new_u8();
    const uint8_t value = 42;
    uint8_t result = 0;
    if (write_u8((uint32_t)(u8 >> 32), &value) != BLOCKED) return __LINE__;
    if (read_u8((uint32_t)u8, &result) != 0 || result != 42) return __LINE__;
    // The other function has another number for the same type.
    drop_u8((uint32_t)u8);

    const uint64_t u16 = new_u16();
    const uint16_t values[2] = {1000, 2000};
    uint16_t results[2] = {0};
    if ((uint32_t)write_u16((uint32_t)(u16 >> 32), values, 2) != BLOCKED) return __LINE__;
    if (read_u16((uint32_t)u16, results, 2) >> 4 != 2 || results[1] != 2000) return __LINE__;
    drop_u16((uint32_t)u16);

    drop_nested((uint32_t)new_nested());
    const uint64_t pairs = new_pairs();
    drop_pairs((uint32_t)pairs);
    drop_writable_pairs((uint32_t)(pairs >> 32));

    const uint64_t unit = new_unit();
    if ((uint32_t)write_unit((uint32_t)(unit >> 32), NULL, 3) != BLOCKED) return __LINE__;
    if (read_unit((uint32_t)unit, NULL, 2) >> 4 != 2) return __LINE__;
    if (cancel_write_unit((uint32_t)(unit >> 32)) >> 4 != 2) return __LINE__;
    drop_writable_unit((uint32_t)(unit >> 32));
    drop_unit((uint32_t)unit);
    return 0;
}
