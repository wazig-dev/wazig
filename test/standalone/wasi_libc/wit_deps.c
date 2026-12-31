#include <stdint.h>

__attribute__((export_name("test:file/api#f"))) void f(uint32_t n) { (void)n; }
__attribute__((export_name("test:versions/api@1.0.0#version"))) uint32_t version_1(void) { return 1; }
__attribute__((export_name("test:versions/api@2.0.0#version"))) uint64_t version_2(void) { return 2; }
__attribute__((export_name("version"))) uint32_t version(void) { return 3; }
