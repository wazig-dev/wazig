/*
 * Copyright (c) 2015 Andrew Kelley
 *
 * This file is part of zig, which is MIT licensed.
 * See http://opensource.org/licenses/MIT
 */


/*
 * The point of this file is to contain all the LLVM C++ API interaction so that:
 * 1. The compile time of other files is kept under control.
 * 2. Provide a C interface to the LLVM functions we need for self-hosting purposes.
 * 3. Prevent C++ from infecting the rest of the project.
 */

#include "zig_llvm.h"

#if __GNUC__ >= 9
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Winit-list-lifetime"
#endif

#include <llvm/ADT/MapVector.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/Analysis/AliasAnalysis.h>
#include <llvm/Analysis/TargetLibraryInfo.h>
#include <llvm/Analysis/TargetTransformInfo.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/Demangle/Demangle.h>
#include <llvm/IR/AttributeMask.h>
#include <llvm/IR/DiagnosticInfo.h>
#include <llvm/IR/DiagnosticPrinter.h>
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/InlineAsm.h>
#include <llvm/IR/InstIterator.h>
#include <llvm/IR/Instructions.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/Operator.h>
#include <llvm/IR/OptBisect.h>
#include <llvm/IR/PassManager.h>
#include <llvm/IR/Verifier.h>
#include <llvm/InitializePasses.h>
#include <llvm/LTO/LTO.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Passes/OptimizationLevel.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Passes/StandardInstrumentations.h>
#include <llvm/Object/Archive.h>
#include <llvm/Object/ArchiveWriter.h>
#include <llvm/PassRegistry.h>
#include <llvm/Support/Caching.h>
#include <llvm/Support/CommandLine.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/TimeProfiler.h>
#include <llvm/Support/Timer.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/Target/TargetOptions.h>
#include <llvm/Target/CodeGenCWrappers.h>
#include <llvm/Transforms/IPO.h>
#include <llvm/Transforms/IPO/AlwaysInliner.h>
#include <llvm/Transforms/IPO/GlobalDCE.h>
#include <llvm/Transforms/Instrumentation/ThreadSanitizer.h>
#include <llvm/Transforms/Instrumentation/SanitizerCoverage.h>
#include <llvm/Transforms/Scalar.h>
#include <llvm/Transforms/Utils.h>
#include <llvm/Transforms/Utils/AddDiscriminators.h>
#include <llvm/Transforms/Utils/CanonicalizeAliases.h>
#include <llvm/Transforms/Utils/ModuleUtils.h>
#include <llvm/Transforms/Utils/NameAnonGlobals.h>

#include <lld/Common/Driver.h>

#if __GNUC__ >= 9
#pragma GCC diagnostic pop
#endif

#include <new>

#include <stdlib.h>

using namespace llvm;

#ifndef NDEBUG
static const bool assertions_on = true;
#else
static const bool assertions_on = false;
#endif

LLVMTargetMachineRef ZigLLVMCreateTargetMachine(LLVMTargetRef T, const char *Triple,
    const char *CPU, const char *Features, LLVMCodeGenOptLevel Level, LLVMRelocMode Reloc,
    LLVMCodeModel CodeModel, bool function_sections, bool data_sections, ZigLLVMFloatABI float_abi,
    const char *abi_name, bool emulated_tls)
{
    std::optional<Reloc::Model> RM;
    switch (Reloc){
        case LLVMRelocStatic:
            RM = Reloc::Static;
            break;
        case LLVMRelocPIC:
            RM = Reloc::PIC_;
            break;
        case LLVMRelocDynamicNoPic:
            RM = Reloc::DynamicNoPIC;
            break;
        case LLVMRelocROPI:
            RM = Reloc::ROPI;
            break;
        case LLVMRelocRWPI:
            RM = Reloc::RWPI;
            break;
        case LLVMRelocROPI_RWPI:
            RM = Reloc::ROPI_RWPI;
            break;
        default:
            break;
    }

    bool JIT;
    std::optional<CodeModel::Model> CM = unwrap(CodeModel, JIT);

    CodeGenOptLevel OL;
    switch (Level) {
        case LLVMCodeGenLevelNone:
            OL = CodeGenOptLevel::None;
            break;
        case LLVMCodeGenLevelLess:
            OL = CodeGenOptLevel::Less;
            break;
        case LLVMCodeGenLevelAggressive:
            OL = CodeGenOptLevel::Aggressive;
            break;
        default:
            OL = CodeGenOptLevel::Default;
            break;
    }

    TargetOptions opt;

    opt.UseInitArray = true;
    opt.FunctionSections = function_sections;
    opt.DataSections = data_sections;
    switch (float_abi) {
        case ZigLLVMFloatABI_Default:
            opt.FloatABIType = FloatABI::Default;
            break;
        case ZigLLVMFloatABI_Soft:
            opt.FloatABIType = FloatABI::Soft;
            break;
        case ZigLLVMFloatABI_Hard:
            opt.FloatABIType = FloatABI::Hard;
            break;
    }

    if (abi_name != nullptr) {
        opt.MCOptions.ABIName = abi_name;
    }

    if (emulated_tls) {
        opt.EmulatedTLS = true;
    }

    TargetMachine *TM = reinterpret_cast<Target*>(T)->createTargetMachine(
        llvm::Triple(Triple),
        CPU,
        Features,
        opt,
        RM,
        CM,
        OL,
        JIT);

    return reinterpret_cast<LLVMTargetMachineRef>(TM);
}

namespace {
// LLVM's time profiler can provide a hierarchy view of the time spent
// in each component. It generates JSON report in Chrome's "Trace Event"
// format. So the report can be easily visualized by the Chrome browser.
struct TimeTracerRAII {
  // Granularity in ms
  unsigned TimeTraceGranularity;
  StringRef TimeTraceFile, OutputFilename;
  bool EnableTimeTrace;

  TimeTracerRAII(StringRef ProgramName, StringRef OF)
    : TimeTraceGranularity(500U),
      TimeTraceFile(std::getenv("ZIG_LLVM_TIME_TRACE_FILE")),
      OutputFilename(OF),
      EnableTimeTrace(!TimeTraceFile.empty()) {
    if (EnableTimeTrace) {
      if (const char *G = std::getenv("ZIG_LLVM_TIME_TRACE_GRANULARITY"))
        TimeTraceGranularity = (unsigned)std::atoi(G);

      llvm::timeTraceProfilerInitialize(TimeTraceGranularity, ProgramName);
    }
  }

  ~TimeTracerRAII() {
    if (EnableTimeTrace) {
      if (auto E = llvm::timeTraceProfilerWrite(TimeTraceFile, OutputFilename)) {
        handleAllErrors(std::move(E), [&](const StringError &SE) {
          errs() << SE.getMessage() << "\n";
        });
        return;
      }
      timeTraceProfilerCleanup();
    }
  }
};
} // end anonymous namespace

static SanitizerCoverageOptions getSanCovOptions(ZigLLVMCoverageOptions z) {
    SanitizerCoverageOptions o;
    o.CoverageType = (SanitizerCoverageOptions::Type)z.CoverageType;
    o.IndirectCalls = z.IndirectCalls;
    o.TraceBB = z.TraceBB;
    o.TraceCmp = z.TraceCmp;
    o.TraceDiv = z.TraceDiv;
    o.TraceGep = z.TraceGep;
    o.Use8bitCounters = z.Use8bitCounters;
    o.TracePC = z.TracePC;
    o.TracePCGuard = z.TracePCGuard;
    o.Inline8bitCounters = z.Inline8bitCounters;
    o.InlineBoolFlag = z.InlineBoolFlag;
    o.PCTable = z.PCTable;
    o.NoPrune = z.NoPrune;
    o.StackDepth = z.StackDepth;
    o.TraceLoads = z.TraceLoads;
    o.TraceStores = z.TraceStores;
    o.CollectControlFlow = z.CollectControlFlow;
    return o;
}

// Whether the types only differ in pointers and integers of the same size.
static bool isSameTypeExceptPointers(Type *a, Type *b, const DataLayout &layout) {
    if (a == b) return true;
    if (a->isPointerTy() != b->isPointerTy()) return CastInst::isBitOrNoopPointerCastable(a, b, layout);
    if (a->getTypeID() != b->getTypeID() || a->getNumContainedTypes() != b->getNumContainedTypes()) return false;
    if (auto *vector = dyn_cast<FixedVectorType>(a)) {
        if (vector->getNumElements() != cast<FixedVectorType>(b)->getNumElements()) return false;
    } else if (auto *array = dyn_cast<ArrayType>(a)) {
        if (array->getNumElements() != cast<ArrayType>(b)->getNumElements()) return false;
    } else if (auto *function = dyn_cast<FunctionType>(a)) {
        if (function->isVarArg() || cast<FunctionType>(b)->isVarArg()) return false;
    } else if (!a->isStructTy()) {
        return false;
    }
    for (unsigned i = 0; i < a->getNumContainedTypes(); i++) {
        if (!isSameTypeExceptPointers(a->getContainedType(i), b->getContainedType(i), layout)) return false;
    }
    return true;
}

// `MergeFunctionsPass` can replace a function by one that has pointers instead of integers, or the other
// way around, but it does not change the types of the calls. Such calls are not valid for WebAssembly.
// LLVM lets them call a new function with the right type, but if the pointers are in vectors, this
// function is only `unreachable`. So add one for these calls that works.
static void fixCallsOfMergedFunctions(Module &llvm_module) {
    LLVMContext &context = llvm_module.getContext();
    const DataLayout &layout = llvm_module.getDataLayout();
    std::vector<Function *> functions;
    for (Function &function : llvm_module) functions.push_back(&function);
    for (Function *function : functions) {
        FunctionType *type = function->getFunctionType();
        MapVector<FunctionType *, std::vector<CallBase *>> calls;
        for (Use &use : function->uses()) {
            auto *call = dyn_cast<CallBase>(use.getUser());
            if (!call || !call->isCallee(&use)) continue;
            FunctionType *call_type = call->getFunctionType();
            if (!isSameTypeExceptPointers(call_type, type, layout)) continue;
            for (unsigned i = 0; i < type->getNumContainedTypes(); i++) {
                if (type->getContainedType(i)->isVectorTy() && type->getContainedType(i) != call_type->getContainedType(i)) {
                    calls[call_type].push_back(call);
                    break;
                }
            }
        }
        for (auto &[call_type, same_type_calls] : calls) {
            Function *wrapper = Function::Create(call_type, Function::PrivateLinkage, function->getName() + "_cast", llvm_module);
            wrapper->setCallingConv(function->getCallingConv());
            AttributeList attributes = function->getAttributes();
            wrapper->setAttributes(attributes);
            wrapper->removeFnAttr(Attribute::Naked);
            wrapper->removeRetAttrs(AttributeFuncs::typeIncompatible(wrapper->getReturnType(), attributes.getRetAttrs()));
            IRBuilder<> builder(BasicBlock::Create(context, "", wrapper));
            SmallVector<Value *> args;
            for (Argument &arg : wrapper->args()) {
                arg.removeAttrs(AttributeFuncs::typeIncompatible(arg.getType(), attributes.getParamAttrs(arg.getArgNo())));
                args.push_back(builder.CreateAggregateCast(&arg, type->getParamType(arg.getArgNo())));
            }
            CallInst *call = builder.CreateCall(function, args);
            call->setTailCall();
            call->setCallingConv(function->getCallingConv());
            call->setAttributes(attributes.removeFnAttributes(context));
            if (type->getReturnType()->isVoidTy()) {
                builder.CreateRetVoid();
            } else {
                builder.CreateRet(builder.CreateAggregateCast(call, call_type->getReturnType()));
            }
            for (CallBase *same_type_call : same_type_calls) same_type_call->setCalledOperand(wrapper);
        }
    }
}

// LLVM's assembler for WebAssembly does not accept names in quotes as operands, but most names of Zig
// functions need them, such as those of generic functions. So this changes them for inline assembly.
static void simplifyNamesInAssembly(Module &llvm_module) {
    for (Function &function : llvm_module) {
        for (Instruction &instruction : instructions(function)) {
            auto *call = dyn_cast<CallBase>(&instruction);
            if (!call || !call->isInlineAsm()) continue;
            for (Value *arg : call->args()) {
                if (auto *address = dyn_cast<PtrToIntOperator>(arg)) arg = address->getPointerOperand();
                auto *global = dyn_cast<GlobalValue>(arg->stripInBoundsOffsets());
                if (!global || !global->hasLocalLinkage()) continue;
                std::string name = global->getName().str();
                for (char &c : name) {
                    if (!isAlnum(c) && c != '_' && c != '.' && c != '$') c = '_';
                }
                if (name.empty() || isDigit(name[0])) name = "_" + name;
                if (name != global->getName()) global->setName(name);
            }
        }
    }
}

// LLVM never finishes compiling a comparison of vectors of f16 for WebAssembly, if the CPU has `simd128`
// but not `fp16`. So compare them as f32, which gives the same result. This has to run right before the
// code generation, because LLVM's optimizer makes such comparisons, also from f32.
static void widenComparisonsOfHalfVectors(Module &llvm_module) {
    for (Function &function : llvm_module) {
        if (function.getFnAttribute("target-features").getValueAsString().contains("+fp16")) continue;
        for (Instruction &instruction : instructions(function)) {
            auto *compare = dyn_cast<FCmpInst>(&instruction);
            if (!compare) continue;
            auto *type = dyn_cast<VectorType>(compare->getOperand(0)->getType());
            if (!type || !type->getElementType()->isHalfTy()) continue;
            IRBuilder<> builder(compare);
            auto *wide_type = VectorType::get(builder.getFloatTy(), type->getElementCount());
            for (Use &operand : compare->operands()) operand.set(builder.CreateFPExt(operand, wide_type));
        }
    }
}

ZIG_EXTERN_C bool ZigLLVMTargetMachineEmitToFile(LLVMTargetMachineRef targ_machine_ref, LLVMModuleRef module_ref,
    char **error_message, const ZigLLVMEmitOptions *options)
{
    TimePassesIsEnabled = options->time_report_out != nullptr;

    raw_fd_ostream *dest_asm_ptr = nullptr;
    raw_fd_ostream *dest_bin_ptr = nullptr;
    raw_fd_ostream *dest_bitcode_ptr = nullptr;

    if (options->asm_filename) {
        std::error_code EC;
        dest_asm_ptr = new(std::nothrow) raw_fd_ostream(options->asm_filename, EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
    }
    if (options->bin_filename) {
        std::error_code EC;
        dest_bin_ptr = new(std::nothrow) raw_fd_ostream(options->bin_filename, EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
    }
    if (options->bitcode_filename) {
        std::error_code EC;
        dest_bitcode_ptr = new(std::nothrow) raw_fd_ostream(options->bitcode_filename, EC, sys::fs::OF_None);
        if (EC) {
            *error_message = strdup((const char *)StringRef(EC.message()).bytes_begin());
            return true;
        }
    }

    std::unique_ptr<raw_fd_ostream> dest_asm(dest_asm_ptr),
                                    dest_bin(dest_bin_ptr),
                                    dest_bitcode(dest_bitcode_ptr);


    auto PID = sys::Process::getProcessId();
    std::string ProcName = "zig-";
    ProcName += std::to_string(PID);
    TimeTracerRAII TimeTracer(ProcName,
                              options->bin_filename? options->bin_filename : options->asm_filename);

    TargetMachine &target_machine = *reinterpret_cast<TargetMachine*>(targ_machine_ref);

    if (options->allow_fast_isel) {
        target_machine.setO0WantsFastISel(true);
    } else {
        target_machine.setFastISel(false);
    }

    if (!options->allow_machine_outliner) {
        target_machine.setMachineOutliner(false);
    }

    Module &llvm_module = *unwrap(module_ref);

    if (options->remove_unused) {
        // Something with its own section can be used without a reference, for example through the
        // bounds of the section.
        SmallVector<GlobalValue *> with_section;
        for (GlobalObject &object : llvm_module.global_objects()) {
            if (object.hasSection() && !object.isDeclaration() && !object.getName().starts_with("llvm.")) {
                with_section.push_back(&object);
            }
        }
        appendToCompilerUsed(llvm_module, with_section);
    }

    // Pipeline configurations
    PipelineTuningOptions pipeline_opts;
    pipeline_opts.LoopUnrolling = !options->is_debug;
    // For aarch64_be, this makes vectors of i128, which LLVM then compiles wrongly.
    pipeline_opts.SLPVectorization = !options->is_debug && llvm_module.getTargetTriple().getArch() != Triple::aarch64_be;
    pipeline_opts.LoopVectorization = false; // https://github.com/llvm/llvm-project/issues/186922
    pipeline_opts.LoopInterleaving = !options->is_debug;
    pipeline_opts.MergeFunctions = !options->is_debug;

    // Instrumentations
    PassInstrumentationCallbacks instr_callbacks;
    StandardInstrumentations std_instrumentations(llvm_module.getContext(), false);
    std_instrumentations.registerCallbacks(instr_callbacks);

    std::optional<PGOOptions> opt_pgo_options = {};
    PassBuilder pass_builder(&target_machine, pipeline_opts,
                             opt_pgo_options, &instr_callbacks);

    LoopAnalysisManager loop_am;
    FunctionAnalysisManager function_am;
    CGSCCAnalysisManager cgscc_am;
    ModuleAnalysisManager module_am;

    // Register the AA manager first so that our version is the one used
    function_am.registerPass([&] {
      return pass_builder.buildDefaultAAPipeline();
    });

    Triple target_triple(llvm_module.getTargetTriple());
    auto tlii = std::make_unique<TargetLibraryInfoImpl>(target_triple);
    function_am.registerPass([&] { return TargetLibraryAnalysis(*tlii); });

    // Initialize the AnalysisManagers
    pass_builder.registerModuleAnalyses(module_am);
    pass_builder.registerCGSCCAnalyses(cgscc_am);
    pass_builder.registerFunctionAnalyses(function_am);
    pass_builder.registerLoopAnalyses(loop_am);
    pass_builder.crossRegisterProxies(loop_am, function_am, cgscc_am, module_am);

    pass_builder.registerPipelineStartEPCallback([&](ModulePassManager &module_pm, OptimizationLevel level) {
        // Verify the input
        if (assertions_on) {
            module_pm.addPass(VerifierPass());
        }

        if (options->remove_unused) {
            module_pm.addPass(GlobalDCEPass());
        }

        if (!options->is_debug) {
            module_pm.addPass(createModuleToFunctionPassAdaptor(AddDiscriminatorsPass()));
        }
    });

    const bool early_san = options->is_debug;

    pass_builder.registerOptimizerEarlyEPCallback([&](ModulePassManager &module_pm, OptimizationLevel level, ThinOrFullLTOPhase lto_phase) {
        if (early_san) {
            // Code coverage instrumentation.
            if (options->sancov) {
                module_pm.addPass(SanitizerCoveragePass(getSanCovOptions(options->coverage)));
            }

            // Thread sanitizer
            if (options->tsan) {
                module_pm.addPass(ModuleThreadSanitizerPass());
                module_pm.addPass(createModuleToFunctionPassAdaptor(ThreadSanitizerPass()));
            }
        }
    });

    pass_builder.registerOptimizerLastEPCallback([&](ModulePassManager &module_pm, OptimizationLevel level, ThinOrFullLTOPhase lto_phase) {
        if (!early_san) {
            // Code coverage instrumentation.
            if (options->sancov) {
                module_pm.addPass(SanitizerCoveragePass(getSanCovOptions(options->coverage)));
            }

            // Thread sanitizer
            if (options->tsan) {
                module_pm.addPass(ModuleThreadSanitizerPass());
                module_pm.addPass(createModuleToFunctionPassAdaptor(ThreadSanitizerPass()));
            }
        }

        // Verify the output
        if (assertions_on) {
            module_pm.addPass(VerifierPass());
        }
    });

    ModulePassManager module_pm;
    OptimizationLevel opt_level;
    // Setting up the optimization level
    if (options->is_debug)
      opt_level = OptimizationLevel::O0;
    else if (options->is_small)
      opt_level = OptimizationLevel::Oz;
    else
      opt_level = OptimizationLevel::O3;

    // Initialize the PassManager
    if (opt_level == OptimizationLevel::O0) {
      module_pm = pass_builder.buildO0DefaultPipeline(opt_level, static_cast<ThinOrFullLTOPhase>(options->lto));
    } else if (options->lto) {
      module_pm = pass_builder.buildLTOPreLinkDefaultPipeline(opt_level);
    } else {
      module_pm = pass_builder.buildPerModuleDefaultPipeline(opt_level);
    }

    // Unfortunately we don't have new PM for code generation
    legacy::PassManager codegen_pm;
    codegen_pm.add(
      createTargetTransformInfoWrapperPass(target_machine.getTargetIRAnalysis()));

    if (dest_bin && !options->lto) {
        if (target_machine.addPassesToEmitFile(codegen_pm, *dest_bin, nullptr, CodeGenFileType::ObjectFile)) {
            *error_message = strdup("TargetMachine can't emit an object file");
            return true;
        }
    }
    if (dest_asm) {
        if (target_machine.addPassesToEmitFile(codegen_pm, *dest_asm, nullptr, CodeGenFileType::AssemblyFile)) {
            *error_message = strdup("TargetMachine can't emit an assembly file");
            return true;
        }
    }

    // Optimization phase
    module_pm.run(llvm_module, module_am);
    if (target_triple.isWasm()) {
        if (pipeline_opts.MergeFunctions) fixCallsOfMergedFunctions(llvm_module);
        simplifyNamesInAssembly(llvm_module);
        widenComparisonsOfHalfVectors(llvm_module);
    }

    // Code generation phase
    codegen_pm.run(llvm_module);

    if (options->llvm_ir_filename) {
        if (LLVMPrintModuleToFile(module_ref, options->llvm_ir_filename, error_message)) {
            return true;
        }
    }

    if (dest_bin && options->lto) {
        WriteBitcodeToFile(llvm_module, *dest_bin);
    }
    if (dest_bitcode) {
        WriteBitcodeToFile(llvm_module, *dest_bitcode);
    }

    // This must only happen once we know we've succeeded and will be returning `false`, because
    // this code `malloc`s memory which will become owned by the caller (in Zig code).
    if (options->time_report_out != nullptr) {
        std::string out_str;
        auto os = raw_string_ostream(out_str);
        TimerGroup::printAll(os);
        TimerGroup::clearAll();
        auto c_str = (char *)malloc(out_str.length() + 1);
        strcpy(c_str, out_str.c_str());
        *options->time_report_out = c_str;
    }
    return false;
}

void ZigLLVMSetOptBisectLimit(LLVMContextRef context_ref, int limit) {
    static OptBisect opt_bisect;
    opt_bisect.setIntervals({0, limit});
    unwrap(context_ref)->setOptPassGate(opt_bisect);
}

struct ZigDiagnosticHandler : public DiagnosticHandler {
    bool BrokenDebugInfo;
    ZigDiagnosticHandler() : BrokenDebugInfo(false) {}
    bool handleDiagnostics(const DiagnosticInfo &DI) override {
        // This dyn_cast should be casting to DiagnosticInfoIgnoringInvalidDebugMetadata
        // but DiagnosticInfoIgnoringInvalidDebugMetadata is treated as DiagnosticInfoDebugMetadataVersion
        // because of a bug in LLVM (see https://github.com/ziglang/zig/issues/19161).
        // After this is fixed add an additional check for DiagnosticInfoIgnoringInvalidDebugMetadata
        // but don't remove the current one as both indicate that debug info is broken.
        if (auto *Remark = dyn_cast<DiagnosticInfoDebugMetadataVersion>(&DI)) {
            BrokenDebugInfo = true;
        }
        return false;
    }
};

void ZigLLVMEnableBrokenDebugInfoCheck(LLVMContextRef context_ref) {
    unwrap(context_ref)->setDiagnosticHandler(std::make_unique<ZigDiagnosticHandler>());
}

bool ZigLLVMGetBrokenDebugInfo(LLVMContextRef context_ref) {
    return ((const ZigDiagnosticHandler*)
        unwrap(context_ref)->getDiagHandlerPtr())->BrokenDebugInfo;
}

void ZigLLVMParseCommandLineOptions(size_t argc, const char *const *argv) {
    cl::ParseCommandLineOptions(argc, argv);
}

bool ZigLLVMWriteArchive(const char *archive_name, const char **file_names, size_t file_name_count,
    ZigLLVMArchiveKind archive_kind, size_t *err_file_index_out, char **err_msg_out)
{
    SmallVector<NewArchiveMember, 4> new_members;
    for (size_t i = 0; i < file_name_count; i += 1) {
        Expected<NewArchiveMember> new_member = NewArchiveMember::getFile(file_names[i], true);
        Error err = new_member.takeError();
        if (err) {
            *err_file_index_out = i;
            const std::string msg = toString(std::move(err));
            *err_msg_out = (char *)malloc(msg.length() + 1);
            strcpy(*err_msg_out, msg.c_str());
            return true;
        }
        // Like `ar`, store only the file name. The path contains a random name.
        new_member->MemberName = sys::path::filename(new_member->MemberName);
        new_members.push_back(std::move(*new_member));
    }
    Error err = writeArchive(archive_name, new_members,
        SymtabWritingMode::NormalSymtab, static_cast<object::Archive::Kind>(archive_kind), true, false, nullptr);

    if (err) {
        *err_file_index_out = file_name_count;
        const std::string msg = toString(std::move(err));
        *err_msg_out = (char *)malloc(msg.length() + 1);
        strcpy(*err_msg_out, msg.c_str());
        return true;
    }

    return false;
}

char *ZigLLVMDemangle(const char *name_ptr, size_t name_len) {
    std::string result;
    if (!nonMicrosoftDemangle(std::string_view(name_ptr, name_len), result)) return nullptr;
    return strdup(result.c_str());
}

bool ZigLLVMReadBitcodeSymbols(const char *bytes_ptr, size_t bytes_len, const char *arch, void *context,
    void (*on_symbol)(void *context, const ZigLLVMBitcodeSymbol *symbol), char **error_message)
{
    Expected<std::unique_ptr<lto::InputFile>> file =
        lto::InputFile::create(MemoryBufferRef(StringRef(bytes_ptr, bytes_len), "bitcode"));
    if (!file) {
        *error_message = strdup(toString(file.takeError()).c_str());
        return true;
    }
    const Triple triple((*file)->getTargetTriple());
    if (triple.getArchName() != arch) {
        *error_message = strdup(("it is for " + triple.getArchName() + ", not for " + arch).str().c_str());
        return true;
    }

    const auto comdats = (*file)->getComdatTable();
    for (const lto::InputFile::Symbol &symbol : (*file)->symbols()) {
        const StringRef name = symbol.getName();
        const int comdat_index = symbol.getComdatIndex();
        const StringRef comdat_name = comdat_index == -1 ? StringRef() : comdats[comdat_index].first;
        const ZigLLVMBitcodeSymbol info = {
            name.data(),
            name.size(),
            comdat_index == -1 ? nullptr : comdat_name.data(),
            comdat_name.size(),
            symbol.isUndefined(),
            symbol.isWeak(),
            symbol.getVisibility() != GlobalValue::DefaultVisibility,
            symbol.isExecutable(),
            symbol.isTLS(),
        };
        on_symbol(context, &info);
    }
    return false;
}

bool ZigLLVMRunLto(const ZigLLVMLtoInput *inputs_ptr, size_t inputs_len, const char *cpu,
    const char *features, unsigned opt_level, ZigLLVMLtoReloc reloc, bool wasm_exceptions, void *context,
    void (*on_object)(void *context, const char *bytes_ptr, size_t bytes_len), char **error_message)
{
    std::string errors;
    std::mutex mutex;

    lto::Config config;
    // For code that LLVM adds. Functions in the bitcode have their own features.
    config.CPU = cpu;
    SmallVector<StringRef> features_list;
    StringRef(features).split(features_list, ',', -1, false);
    for (StringRef feature : features_list) config.MAttrs.push_back(feature.str());
    config.Options.UseInitArray = true;
    // The linker removes unused functions and data by section.
    config.Options.FunctionSections = true;
    config.Options.DataSections = true;
    // LTO does not inherit Clang's exception settings from the bitcode.
    if (wasm_exceptions) config.Options.ExceptionModel = ExceptionHandling::Wasm;
    switch (reloc) {
        case ZigLLVMLtoReloc_Static: config.RelocModel = Reloc::Static; break;
        case ZigLLVMLtoReloc_PIC: config.RelocModel = Reloc::PIC_; break;
        case ZigLLVMLtoReloc_AsCompiled: config.RelocModel = std::nullopt; break;
    }
    config.OptLevel = opt_level;
    config.CGOptLevel = *CodeGenOpt::getLevel(opt_level);
    config.PreCodeGenModuleHook = [](unsigned, const Module &llvm_module) {
        if (llvm_module.getTargetTriple().isWasm()) widenComparisonsOfHalfVectors(const_cast<Module &>(llvm_module));
        return true;
    };
    config.DiagHandler = [&](const DiagnosticInfo &info) {
        std::string text;
        raw_string_ostream stream(text);
        DiagnosticPrinterRawOStream printer(stream);
        info.print(printer);

        std::lock_guard<std::mutex> guard(mutex);
        switch (info.getSeverity()) {
            case DS_Error:
                if (!errors.empty()) errors += "\n";
                errors += text;
                break;
            case DS_Warning:
                errs() << "warning: " << text << "\n";
                break;
            case DS_Remark:
            case DS_Note:
                errs() << "note: " << text << "\n";
                break;
        }
    };

    lto::LTO lto(std::move(config), lto::createInProcessThinBackend(heavyweight_hardware_concurrency()));

    auto fail = [&](Error err) {
        std::string text = toString(std::move(err));
        if (!errors.empty()) text = errors + "\n" + text;
        *error_message = strdup(text.c_str());
        return true;
    };

    for (size_t i = 0; i < inputs_len; i += 1) {
        const ZigLLVMLtoInput &input = inputs_ptr[i];
        Expected<std::unique_ptr<lto::InputFile>> file =
            lto::InputFile::create(MemoryBufferRef(StringRef(input.bytes_ptr, input.bytes_len), input.id));
        if (!file) return fail(file.takeError());

        const size_t symbols_len = (*file)->symbols().size();
        if (symbols_len != input.resolutions_len)
            return fail(createStringError("%s: the number of symbols changed", input.id));
        std::vector<lto::SymbolResolution> resolutions(symbols_len);
        for (size_t j = 0; j < symbols_len; j += 1) {
            resolutions[j].Prevailing = (input.resolutions_ptr[j] & ZigLLVMLtoResolution_Prevailing) != 0;
            resolutions[j].VisibleToRegularObj = (input.resolutions_ptr[j] & ZigLLVMLtoResolution_Visible) != 0;
        }
        if (Error err = lto.add(std::move(*file), resolutions)) return fail(std::move(err));
    }

    // Threads write to different elements at the same time.
    std::vector<SmallString<0>> objects(lto.getMaxTasks());
    Error err = lto.run([&](unsigned task, const Twine &) {
        return std::make_unique<CachedFileStream>(std::make_unique<raw_svector_ostream>(objects[task]));
    });
    if (err) return fail(std::move(err));
    if (!errors.empty()) {
        *error_message = strdup(errors.c_str());
        return true;
    }

    for (const SmallString<0> &object : objects) {
        if (!object.empty()) on_object(context, object.data(), object.size());
    }
    return false;
}

// The header file in LLD 16 exposed these functions. As of 17 they are only
// exposed via a macro ("LLD_HAS_DRIVER") which I have copied and pasted the
// body of here so that you don't have to wonder what it is doing.
namespace lld {
    namespace coff {
        bool link(llvm::ArrayRef<const char *> args, llvm::raw_ostream &stdoutOS,
                llvm::raw_ostream &stderrOS, bool exitEarly, bool disableOutput);
    }
    namespace elf {
        bool link(llvm::ArrayRef<const char *> args, llvm::raw_ostream &stdoutOS,
                llvm::raw_ostream &stderrOS, bool exitEarly, bool disableOutput);
    }
    namespace wasm {
        bool link(llvm::ArrayRef<const char *> args, llvm::raw_ostream &stdoutOS,
                llvm::raw_ostream &stderrOS, bool exitEarly, bool disableOutput);
    }
}

bool ZigLLDLinkCOFF(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    std::vector<const char *> args(argv, argv + argc);
    return lld::coff::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

bool ZigLLDLinkELF(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    std::vector<const char *> args(argv, argv + argc);
    return lld::elf::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

bool ZigLLDLinkWasm(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    std::vector<const char *> args(argv, argv + argc);
    return lld::wasm::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

static_assert((FloatABI::ABIType)ZigLLVMFloatABI_Default == FloatABI::ABIType::Default, "");
static_assert((FloatABI::ABIType)ZigLLVMFloatABI_Soft == FloatABI::ABIType::Soft, "");
static_assert((FloatABI::ABIType)ZigLLVMFloatABI_Hard == FloatABI::ABIType::Hard, "");

static_assert((object::Archive::Kind)ZigLLVMArchiveKind_GNU == object::Archive::Kind::K_GNU, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_GNU64 == object::Archive::Kind::K_GNU64, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_BSD == object::Archive::Kind::K_BSD, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_DARWIN == object::Archive::Kind::K_DARWIN, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_DARWIN64 == object::Archive::Kind::K_DARWIN64, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_COFF == object::Archive::Kind::K_COFF, "");
static_assert((object::Archive::Kind)ZigLLVMArchiveKind_AIXBIG == object::Archive::Kind::K_AIXBIG, "");

#ifdef __wasi__
#include <errno.h>
#include <limits.h>

extern "C" unsigned long getauxval(unsigned long item) {
    // WASI has no <sys/auxv.h>.
    const unsigned long at_pagesz = 6;
    if (item == at_pagesz) return PAGESIZE;
    errno = ENOENT;
    return 0;
}

extern "C" int __cxa_atexit(void (*dtor)(void *), void *obj, void *dso_symbol);
extern "C" int __cxa_thread_atexit(void (*dtor)(void *), void *obj, void *dso_symbol) {
    return __cxa_atexit(dtor, obj, dso_symbol);
}
#endif


