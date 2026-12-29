/*
 * Copyright (c) 2015 Andrew Kelley
 *
 * This file is part of zig, which is MIT licensed.
 * See http://opensource.org/licenses/MIT
 */

#ifndef ZIG_ZIG_LLVM_HPP
#define ZIG_ZIG_LLVM_HPP

#include <stdbool.h>
#include <stddef.h>
#include <llvm-c/Core.h>
#include <llvm-c/Analysis.h>
#include <llvm-c/Target.h>
#include <llvm-c/TargetMachine.h>

#ifdef __cplusplus
#define ZIG_EXTERN_C extern "C"
#else
#define ZIG_EXTERN_C
#endif

// ATTENTION: If you modify this file, be sure to update the corresponding
// extern function declarations in the self-hosted compiler.

// synchronize with llvm/include/Transforms/Instrumentation.h::SanitizerCoverageOptions::Type
// synchronize with codegen/llvm/bindings.zig::TargetMachine::EmitOptions::Coverage::Type
enum ZigLLVMCoverageType {
    ZigLLVMCoverageType_None = 0,
    ZigLLVMCoverageType_Function,
    ZigLLVMCoverageType_BB,
    ZigLLVMCoverageType_Edge
};

struct ZigLLVMCoverageOptions {
    ZigLLVMCoverageType CoverageType;
    bool IndirectCalls;
    bool TraceBB;
    bool TraceCmp;
    bool TraceDiv;
    bool TraceGep;
    bool Use8bitCounters;
    bool TracePC;
    bool TracePCGuard;
    bool Inline8bitCounters;
    bool InlineBoolFlag;
    bool PCTable;
    bool NoPrune;
    bool StackDepth;
    bool TraceLoads;
    bool TraceStores;
    bool CollectControlFlow;
};

// synchronize with llvm/include/Pass.h::ThinOrFullLTOPhase
// synchronize with codegen/llvm/bindings.zig::EmitOptions::LtoPhase
enum ZigLLVMThinOrFullLTOPhase {
    ZigLLVMThinOrFullLTOPhase_None,
    ZigLLVMThinOrFullLTOPhase_ThinPreLink,
    ZigLLVMThinOrFullLTOPhase_ThinkPostLink,
    ZigLLVMThinOrFullLTOPhase_FullPreLink,
    ZigLLVMThinOrFullLTOPhase_FullPostLink,
};

struct ZigLLVMEmitOptions {
    bool is_debug;
    bool is_small;
    // If not null, and `ZigLLVMTargetMachineEmitToFile` returns `false` indicating success, this
    // `char *` will be populated with a `malloc`-allocated string containing the serialized (as
    // JSON) time report data. The caller is responsible for freeing that memory.
    char **time_report_out;
    bool tsan;
    bool sancov;
    ZigLLVMThinOrFullLTOPhase lto;
    bool allow_fast_isel;
    bool allow_machine_outliner;
    // Whether to start with the removal of what nothing uses, except if it has its own section.
    bool remove_unused;
    const char *asm_filename;
    const char *bin_filename;
    const char *llvm_ir_filename;
    const char *bitcode_filename;
    ZigLLVMCoverageOptions coverage;
};

// synchronize with llvm/include/Object/Archive.h::Object::Archive::Kind
// synchronize with codegen/llvm/bindings.zig::ArchiveKind
enum ZigLLVMArchiveKind {
    ZigLLVMArchiveKind_GNU,
    ZigLLVMArchiveKind_GNU64,
    ZigLLVMArchiveKind_BSD,
    ZigLLVMArchiveKind_DARWIN,
    ZigLLVMArchiveKind_DARWIN64,
    ZigLLVMArchiveKind_COFF,
    ZigLLVMArchiveKind_AIXBIG,
};

// synchronize with llvm/include/Target/TargetOptions.h::FloatABI::ABIType
// synchronize with codegen/llvm/bindings.zig::TargetMachine::FloatABI
enum ZigLLVMFloatABI {
    ZigLLVMFloatABI_Default, // Target-specific (either soft or hard depending on triple, etc).
    ZigLLVMFloatABI_Soft,    // Soft float.
    ZigLLVMFloatABI_Hard     // Hard float.
};

ZIG_EXTERN_C bool ZigLLVMTargetMachineEmitToFile(LLVMTargetMachineRef targ_machine_ref, LLVMModuleRef module_ref,
    char **error_message, const ZigLLVMEmitOptions *options);

// Everything that generates code has to call this first. It can be called more than once.
ZIG_EXTERN_C void ZigLLVMRegisterWorkarounds(void);

ZIG_EXTERN_C LLVMTargetMachineRef ZigLLVMCreateTargetMachine(LLVMTargetRef T, const char *Triple,
    const char *CPU, const char *Features, LLVMCodeGenOptLevel Level, LLVMRelocMode Reloc,
    LLVMCodeModel CodeModel, bool function_sections, bool data_sections, ZigLLVMFloatABI float_abi,
    const char *abi_name, bool emulated_tls);

ZIG_EXTERN_C void ZigLLVMSetOptBisectLimit(LLVMContextRef context_ref, int limit);

ZIG_EXTERN_C void ZigLLVMEnableBrokenDebugInfoCheck(LLVMContextRef context_ref);
ZIG_EXTERN_C bool ZigLLVMGetBrokenDebugInfo(LLVMContextRef context_ref);

ZIG_EXTERN_C void ZigLLVMParseCommandLineOptions(size_t argc, const char *const *argv);

ZIG_EXTERN_C bool ZigLLDLinkCOFF(int argc, const char **argv, bool can_exit_early, bool disable_output);
ZIG_EXTERN_C bool ZigLLDLinkELF(int argc, const char **argv, bool can_exit_early, bool disable_output);
ZIG_EXTERN_C bool ZigLLDLinkWasm(int argc, const char **argv, bool can_exit_early, bool disable_output);

// On error, populates `*err_file_index_out` and `*err_msg_out` and returns `true`. The caller is
// responsible for freeing `*err_msg_out` using `free`.
//
// If an error occurs reading an input file, `*err_file_index_out` is set to the index of that input
// file in `file_names`. Otherwise, `*err_file_index_out` is set to `file_name_count`.
ZIG_EXTERN_C bool ZigLLVMWriteArchive(const char *archive_name, const char **file_names, size_t file_name_count,
    ZigLLVMArchiveKind archive_kind, size_t *err_file_index_out, char **err_msg_out);

// Lets the thread sanitizer replace functions of a static libc and call the original ones.
//
// Copies the archive of the thread sanitizer and `libc_len` archives of libc. If both define a symbol,
// it has `prefix` before its name in the copies of libc, also where libc uses it. The exceptions are
// `shared_names`. References of the thread sanitizer to the new names are weak in the original, and strong
// in the copy if libc has the symbol, so that the linker takes it from the archive.
//
// On error, populates `*error_message` and returns `true`. The caller has to free it using `free`.
ZIG_EXTERN_C bool ZigLLVMSeparateLibCFromTsan(const char *tsan_in, const char *tsan_out, const char *const *libc_in,
    const char *const *libc_out, size_t libc_len, const char *prefix, const char *const *shared_names_ptr,
    size_t shared_names_len, char **error_message);
// synchronize with codegen/llvm/bindings.zig::BitcodeSymbol
struct ZigLLVMBitcodeSymbol {
    const char *name_ptr;
    size_t name_len;
    // Null if the symbol is not in a comdat.
    const char *comdat_name_ptr;
    size_t comdat_name_len;
    bool is_undefined;
    bool is_weak;
    bool is_hidden;
    bool is_function;
    bool is_tls;
};

// Calls `on_symbol` for each symbol of a bitcode file. The names are only valid during the call.
// If `has_tls` is not null, sets it to whether the file mentions a thread-local variable. Those that
// other files cannot use are not among the symbols.
// Fails if the bitcode is for another architecture than `arch`.
//
// On error, populates `*error_message`, which the caller frees using `free`, and returns `true`.
/// Returns null if the name is not mangled. The caller has to free the result.
ZIG_EXTERN_C char *ZigLLVMDemangle(const char *name_ptr, size_t name_len);

ZIG_EXTERN_C bool ZigLLVMReadBitcodeSymbols(const char *bytes_ptr, size_t bytes_len, const char *arch, void *context,
    void (*on_symbol)(void *context, const ZigLLVMBitcodeSymbol *symbol), bool *has_tls, char **error_message);

// synchronize with codegen/llvm/bindings.zig::LtoInput
struct ZigLLVMLtoInput {
    // Has to be different for each input.
    const char *id;
    const char *bytes_ptr;
    size_t bytes_len;
    // One for each symbol, in the order of `ZigLLVMReadBitcodeSymbols`.
    const uint8_t *resolutions_ptr;
    size_t resolutions_len;
};

// synchronize with codegen/llvm/bindings.zig::LtoResolution
enum ZigLLVMLtoResolution {
    // The linker has chosen this definition.
    ZigLLVMLtoResolution_Prevailing = 1,
    // Something that is not bitcode uses the symbol, or it is exported.
    ZigLLVMLtoResolution_Visible = 2,
};

// synchronize with codegen/llvm/bindings.zig::LtoReloc
enum ZigLLVMLtoReloc : uint8_t {
    ZigLLVMLtoReloc_Static,
    ZigLLVMLtoReloc_PIC,
    // As the options said that the bitcode was compiled with.
    ZigLLVMLtoReloc_AsCompiled,
};

// Compiles bitcode files to object files, as one program. Calls `on_object` for each of them.
//
// On error, populates `*error_message`, which the caller frees using `free`, and returns `true`.
// Other diagnostics go to stderr.
ZIG_EXTERN_C bool ZigLLVMRunLto(const ZigLLVMLtoInput *inputs_ptr, size_t inputs_len, const char *cpu,
    const char *features, unsigned opt_level, ZigLLVMLtoReloc reloc, bool wasm_exceptions, void *context,
    void (*on_object)(void *context, const char *bytes_ptr, size_t bytes_len), char **error_message);

#endif
