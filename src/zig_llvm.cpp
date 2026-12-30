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
#include <llvm/ADT/StringSet.h>
#include <llvm/Analysis/AliasAnalysis.h>
#include <llvm/Analysis/TargetLibraryInfo.h>
#include <llvm/Analysis/TargetTransformInfo.h>
#include <llvm/Analysis/VectorUtils.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/CodeGen/Passes.h>
#include <llvm/CodeGen/TargetPassConfig.h>
#include <llvm/CodeGen/TargetSubtargetInfo.h>
#include <llvm/Demangle/Demangle.h>
#include <llvm/IR/AttributeMask.h>
#include <llvm/IR/DiagnosticInfo.h>
#include <llvm/IR/DiagnosticPrinter.h>
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/InlineAsm.h>
#include <llvm/IR/InstIterator.h>
#include <llvm/IR/Instructions.h>
#include <llvm/IR/IntrinsicInst.h>
#include <llvm/IR/IntrinsicsHexagon.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/Operator.h>
#include <llvm/IR/OptBisect.h>
#include <llvm/IR/PassManager.h>
#include <llvm/IR/PatternMatch.h>
#include <llvm/IR/Verifier.h>
#include <llvm/InitializePasses.h>
#include <llvm/LTO/LTO.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Passes/OptimizationLevel.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Passes/StandardInstrumentations.h>
#include <llvm/Object/Archive.h>
#include <llvm/Object/ArchiveWriter.h>
#include <llvm/Object/ELFObjectFile.h>
#include <llvm/Object/IRObjectFile.h>
#include <llvm/ObjCopy/ConfigManager.h>
#include <llvm/ObjCopy/ObjCopy.h>
#include <llvm/PassRegistry.h>
#include <llvm/Support/Caching.h>
#include <llvm/Support/CommandLine.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/TimeProfiler.h>
#include <llvm/Support/Timer.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/Target/RegisterTargetPassConfigCallback.h>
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
    ZigLLVMRegisterWorkarounds();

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

namespace {
// Avoids bugs in WebAssemblyISelLowering.cpp of LLVM 22:
//
// * Variadic functions read a vector as it is in memory. But with SIMD, LLVM passes small vectors as
//   16 bytes, and vectors of `i1` with more bits than they have. Without SIMD, it passes each element in at
//   least 4 bytes. So we pass other types.
//
// * With SIMD, `performBitcastCombine` converts comparisons of 32 or 64 elements to integers in parts of 16
//   elements. It puts these parts in the wrong order, and crashes if the compared elements have more than
//   8 bits. So we convert each part of 16 elements on its own.
//
// * With SIMD, `unrollVectorShift` shifts elements of 8 and 16 bits as `i32`. For a logical shift to the
//   right, it does not clear the upper bits, which are not always zero. So we do such shifts with scalars,
//   unless all elements are shifted by the same amount, because there is an instruction for that.
//
// * With SIMD, but without `fp16`, LLVM never finishes compiling a comparison of vectors of `f16`. So we
//   compare them as `f32`, which gives the same result.
//
// This runs just before instruction selection, because LLVM's optimizer also makes such operations. It
// runs for all code that this process compiles, also for C and LTO.
class WasmVectorWorkarounds : public FunctionPass {
public:
    static char ID;

    WasmVectorWorkarounds() : FunctionPass(ID) {}

    StringRef getPassName() const override {
        return "Avoid bugs with vectors for WebAssembly";
    }

    void getAnalysisUsage(AnalysisUsage &AU) const override {
        AU.addRequired<TargetPassConfig>();
        AU.setPreservesCFG();
    }

    bool runOnFunction(Function &F) override {
        const TargetMachine &TM = getAnalysis<TargetPassConfig>().getTM<TargetMachine>();
        const TargetSubtargetInfo &Subtarget = *TM.getSubtargetImpl(F);
        const bool HasSimd = Subtarget.checkFeatures("+simd128") || Subtarget.checkFeatures("+relaxed-simd");
        const bool HasFp16 = Subtarget.checkFeatures("+fp16");

        bool Changed = false;
        for (Instruction &I : make_early_inc_range(instructions(F))) {
            IRBuilder<> B(&I);
            if (auto *Call = dyn_cast<CallBase>(&I)) Changed |= replaceVariadicVectors(*Call, HasSimd, B);
            if (!HasSimd) continue;
            if (auto *Compare = dyn_cast<FCmpInst>(&I); Compare && !HasFp16) Changed |= widenComparison(*Compare, B);

            Value *Replacement = nullptr;
            if (auto *Cast = dyn_cast<BitCastInst>(&I)) {
                Replacement = splitBitcast(Cast->getOperand(0), Cast->getDestTy(), B);
            } else if (I.getOpcode() == Instruction::LShr) {
                Replacement = replaceShift(I, B);
            } else if (I.getOpcode() == Instruction::UDiv || I.getOpcode() == Instruction::URem) {
                // LLVM uses shifts for a constant divisor.
                if (isa<Constant>(I.getOperand(1))) Replacement = replaceShift(I, B);
            } else if (auto *Intrinsic = dyn_cast<IntrinsicInst>(&I)) {
                if (Intrinsic->getIntrinsicID() == Intrinsic::fshl || Intrinsic->getIntrinsicID() == Intrinsic::fshr)
                    Replacement = replaceShift(I, B);
            }
            if (!Replacement) continue;
            I.replaceAllUsesWith(Replacement);
            I.eraseFromParent();
            Changed = true;
        }
        return Changed;
    }

private:
    static bool replaceVariadicVectors(CallBase &Call, bool HasSimd, IRBuilder<> &B) {
        if (!Call.getFunctionType()->isVarArg()) return false;
        const DataLayout &DL = Call.getDataLayout();
        bool Changed = false;
        for (unsigned Index = Call.getFunctionType()->getNumParams(); Index != Call.arg_size(); Index += 1) {
            Value *Arg = Call.getArgOperand(Index);
            if (!isa<FixedVectorType>(Arg->getType())) continue;
            const uint64_t Bits = DL.getTypeSizeInBits(Arg->getType());
            const uint64_t MemoryBits = DL.getTypeAllocSizeInBits(Arg->getType());
            const uint64_t ElementBits = DL.getTypeSizeInBits(Arg->getType()->getScalarType());
            if (MemoryBits > 64) {
                if (HasSimd ? ElementBits >= 8 : ElementBits >= 32 && Bits == MemoryBits) continue;
            }

            // An element that is poison must not change the others.
            Arg = B.CreateFreeze(Arg);
            if (Arg->getType()->isPtrOrPtrVectorTy()) Arg = B.CreatePtrToInt(Arg, DL.getIntPtrType(Arg->getType()));
            Value *Int = HasSimd ? splitBitcast(Arg, B.getIntNTy(Bits), B) : nullptr;
            if (!Int) Int = B.CreateBitCast(Arg, B.getIntNTy(Bits));
            Int = B.CreateZExt(Int, B.getIntNTy(MemoryBits));
            if (MemoryBits > 64) Int = B.CreateBitCast(Int, FixedVectorType::get(B.getInt32Ty(), MemoryBits / 32));
            Call.setArgOperand(Index, Int);
            // The attributes were for a vector.
            Call.setAttributes(Call.getAttributes().removeParamAttributes(Call.getContext(), Index));
            Changed = true;
        }
        return Changed;
    }

    static bool widenComparison(FCmpInst &Compare, IRBuilder<> &B) {
        auto *VectorTy = dyn_cast<VectorType>(Compare.getOperand(0)->getType());
        if (!VectorTy || !VectorTy->getElementType()->isHalfTy()) return false;
        auto *WideTy = VectorType::get(B.getFloatTy(), VectorTy->getElementCount());
        for (Use &Operand : Compare.operands()) Operand.set(B.CreateFPExt(Operand, WideTy));
        return true;
    }

    static Value *splitBitcast(Value *Vector, Type *DestTy, IRBuilder<> &B) {
        auto *VectorTy = dyn_cast<FixedVectorType>(Vector->getType());
        if (!VectorTy || !VectorTy->getElementType()->isIntegerTy(1) || !DestTy->isIntegerTy()) return nullptr;
        const unsigned Len = VectorTy->getNumElements();
        if (Len <= 16 || Len % 16 != 0) return nullptr;

        Value *Result = nullptr;
        for (unsigned Start = 0; Start != Len; Start += 16) {
            Value *Part = B.CreateShuffleVector(Vector, createSequentialMask(Start, 16, 0));
            Value *Bits = B.CreateZExt(B.CreateBitCast(Part, B.getInt16Ty()), DestTy);
            Result = Result ? B.CreateOr(Result, B.CreateShl(Bits, Start)) : Bits;
        }
        return Result;
    }

    // `isSplatValue` does not know conversions.
    static bool isSplat(const Value *V, unsigned Depth = 0) {
        if (isSplatValue(V)) return true;
        if (Depth == 4) return false;
        if (auto *Cast = dyn_cast<CastInst>(V))
            return Cast->getOpcode() != Instruction::BitCast && isSplat(Cast->getOperand(0), Depth + 1);
        if (auto *Op = dyn_cast<BinaryOperator>(V))
            return isSplat(Op->getOperand(0), Depth + 1) && isSplat(Op->getOperand(1), Depth + 1);
        return false;
    }

    // The last operand has the amounts, or the divisors.
    static Value *replaceShift(Instruction &I, IRBuilder<> &B) {
        auto *VectorTy = dyn_cast<FixedVectorType>(I.getType());
        if (!VectorTy || VectorTy->getScalarSizeInBits() > 16) return nullptr;
        const unsigned Len = VectorTy->getNumElements();
        const unsigned OperandCount = isa<CallBase>(I) ? cast<CallBase>(I).arg_size() : I.getNumOperands();
        Value *Last = I.getOperand(OperandCount - 1);

        if (auto *Known = dyn_cast<Constant>(Last)) {
            if (Known->getSplatValue(/*AllowPoison=*/true)) return nullptr;
        } else if (isSplat(Last)) {
            // Instruction selection only sees that if it is in the same block.
            Instruction *Shift = I.clone();
            Shift->setOperand(OperandCount - 1, B.CreateVectorSplat(Len, B.CreateExtractElement(Last, uint64_t(0))));
            return B.Insert(Shift);
        }

        Value *Result = PoisonValue::get(VectorTy);
        for (unsigned Index = 0; Index != Len; Index += 1) {
            SmallVector<Value *, 3> Operands;
            for (unsigned Operand = 0; Operand != OperandCount; Operand += 1)
                Operands.push_back(B.CreateExtractElement(I.getOperand(Operand), Index));
            Value *Element = isa<IntrinsicInst>(I)
                ? B.CreateIntrinsic(cast<IntrinsicInst>(I).getIntrinsicID(), {VectorTy->getElementType()}, Operands)
                : B.CreateBinOp(Instruction::BinaryOps(I.getOpcode()), Operands[0], Operands[1]);
            Result = B.CreateInsertElement(Result, Element, Index);
        }
        return Result;
    }
};

char WasmVectorWorkarounds::ID = 0;
} // end anonymous namespace

namespace {
// Avoids bugs of LLVM 22 for hexagon:
//
// * Rotates and funnel shifts of 32 bits need the amount modulo 32, but LLVM does not add an instruction for
//   that. It also makes them of two shifts, and then drops the `& 31` of the amounts. So we mask the amount
//   with an intrinsic, because LLVM does not look into it.
//
// * LLVM has no instruction for the sign extension of the lower 8 bits of each element of `<2 x i16>`, but it
//   makes that of two shifts, and of a truncation and an extension. So we do it in another way.
//
// * LLVM crashes for a `select` between vectors of `i1` with a condition that is not a vector.
class HexagonWorkarounds : public FunctionPass {
public:
    static char ID;

    HexagonWorkarounds() : FunctionPass(ID) {}

    StringRef getPassName() const override {
        return "Avoid bugs for hexagon";
    }

    void getAnalysisUsage(AnalysisUsage &AU) const override {
        AU.setPreservesCFG();
    }

    bool runOnFunction(Function &F) override {
        using namespace PatternMatch;

        bool Changed = false;
        for (Instruction &I : make_early_inc_range(instructions(F))) {
            IRBuilder<> B(&I);
            Instruction *Shift;
            if (match(&I, m_FShl(m_Value(), m_Value(), m_Value())) || match(&I, m_FShr(m_Value(), m_Value(), m_Value()))) {
                Changed |= maskAmount(I, 2);
            } else if (match(&I, m_c_Or(m_TruncOrSelf(m_CombineAnd(m_Shl(m_Value(), m_Value()), m_Instruction(Shift))),
                                        m_TruncOrSelf(m_LShr(m_Value(), m_Value())))))
            {
                Changed |= maskAmount(*Shift, 1);
            } else if (auto *Select = dyn_cast<SelectInst>(&I)) {
                auto *VectorTy = dyn_cast<FixedVectorType>(I.getType());
                Value *Condition = Select->getCondition();
                if (!VectorTy || !VectorTy->getElementType()->isIntegerTy(1) || Condition->getType()->isVectorTy()) continue;
                Select->setCondition(B.CreateVectorSplat(VectorTy->getNumElements(), Condition));
                Changed = true;
            } else if (I.getType() == FixedVectorType::get(B.getInt16Ty(), 2)) {
                auto Eight = m_ZExtOrSelf(m_SpecificInt(8));
                Value *V;
                Value *Low;
                if (match(&I, m_AShr(m_Shl(m_Value(V), Eight), Eight))) {
                    Low = B.CreateAnd(V, 0xff);
                } else if (match(&I, m_SExt(m_CombineAnd(m_Trunc(m_Value()), m_Value(V)))) &&
                           V->getType()->getScalarSizeInBits() == 8)
                {
                    Low = B.CreateZExt(V, I.getType());
                } else {
                    continue;
                }
                Constant *SignBit = ConstantInt::get(I.getType(), 0x80);
                I.replaceAllUsesWith(B.CreateSub(B.CreateXor(Low, SignBit), SignBit));
                I.eraseFromParent();
                Changed = true;
            }
        }
        return Changed;
    }

private:
    static bool maskAmount(Instruction &I, unsigned Operand) {
        Value *Amount = I.getOperand(Operand);
        if (!Amount->getType()->isIntOrIntVectorTy(32) || isa<Constant>(Amount)) return false;
        IRBuilder<> B(&I);
        auto Mask = [&](Value *V) { return B.CreateIntrinsic(Intrinsic::hexagon_A2_andir, {V, B.getInt32(31)}); };
        // LLVM can do the operation for each element.
        if (auto *VectorTy = dyn_cast<FixedVectorType>(Amount->getType())) {
            const unsigned Len = VectorTy->getNumElements();
            if (Value *Splat = getSplatValue(Amount)) {
                Amount = B.CreateVectorSplat(Len, Mask(Splat));
            } else {
                for (unsigned Index = 0; Index != Len; Index += 1)
                    Amount = B.CreateInsertElement(Amount, Mask(B.CreateExtractElement(Amount, Index)), Index);
            }
        } else {
            Amount = Mask(Amount);
        }
        I.setOperand(Operand, Amount);
        return true;
    }
};

char HexagonWorkarounds::ID = 0;

// Avoids bugs of LLVM 22 with vectors of `half` for s390x with vector registers:
//
// * LLVM splits a load if the length is not a power of two, and crashes for some of the parts. So we load each
//   element on its own.
//
// * LLVM crashes if a vector of 5 to 7 elements is used in another block than the one where it is made. So we
//   use a vector of 8 elements between blocks.
class SystemZHalfVectorWorkarounds : public FunctionPass {
public:
    static char ID;

    SystemZHalfVectorWorkarounds(TargetMachine &TM) : FunctionPass(ID), TM(TM) {}

    StringRef getPassName() const override {
        return "Avoid bugs with vectors of half for SystemZ";
    }

    void getAnalysisUsage(AnalysisUsage &AU) const override {
        AU.setPreservesCFG();
    }

    bool doInitialization(Module &M) override {
        for (Function &F : M) {
            for (Argument &Arg : F.args()) {
                if (!isAffected(Arg.getType())) continue;
                // Without optimization, LLVM treats all parameters as used in another block, because of `FastISel`.
                // But it has no `FastISel` for this CPU.
                TM.setO0WantsFastISel(false);
                TM.setFastISel(false);
                return false;
            }
        }
        return false;
    }

    bool runOnFunction(Function &F) override {
        if (!TM.getSubtargetImpl(F)->checkFeatures("+vector")) return false;

        bool Changed = false;
        for (Instruction &I : make_early_inc_range(instructions(F))) {
            if (auto *Load = dyn_cast<LoadInst>(&I)) Changed |= splitLoad(*Load);
        }
        for (Instruction &I : make_early_inc_range(instructions(F))) {
            if (auto *Phi = dyn_cast<PHINode>(&I); Phi && isAffected(Phi->getType())) Changed |= widenPhi(*Phi);
        }
        for (Argument &Arg : F.args()) {
            if (isAffected(Arg.getType()))
                Changed |= widenUses(Arg, F.getEntryBlock(), F.getEntryBlock().getFirstInsertionPt());
        }
        for (Instruction &I : make_early_inc_range(instructions(F))) {
            // The result of an `invoke` is always used in another block, so this does not help there.
            if (isAffected(I.getType()) && !isa<PHINode>(I) && !I.isTerminator())
                Changed |= widenUses(I, *I.getParent(), std::next(I.getIterator()));
        }
        return Changed;
    }

private:
    TargetMachine &TM;

    static bool splitLoad(LoadInst &Load) {
        auto *VectorTy = dyn_cast<FixedVectorType>(Load.getType());
        if (!VectorTy || !VectorTy->getElementType()->isHalfTy() || Load.isAtomic()) return false;
        const unsigned Len = VectorTy->getNumElements();
        if (isPowerOf2_32(Len)) return false;
        IRBuilder<> B(&Load);
        Type *ElementTy = VectorTy->getElementType();
        Value *Result = PoisonValue::get(VectorTy);
        for (unsigned Index = 0; Index != Len; Index += 1) {
            Value *Ptr = B.CreateConstInBoundsGEP1_64(ElementTy, Load.getPointerOperand(), Index);
            const Align Alignment = commonAlignment(Load.getAlign(), Index * 2);
            Result = B.CreateInsertElement(Result, B.CreateAlignedLoad(ElementTy, Ptr, Alignment, Load.isVolatile()), Index);
        }
        Load.replaceAllUsesWith(Result);
        Load.eraseFromParent();
        return true;
    }

    static bool isAffected(Type *T) {
        auto *VectorTy = dyn_cast<FixedVectorType>(T);
        if (!VectorTy || !VectorTy->getElementType()->isHalfTy()) return false;
        return VectorTy->getNumElements() >= 5 && VectorTy->getNumElements() <= 7;
    }

    static Value *widen(Value *V, IRBuilder<> &B) {
        const unsigned Len = cast<FixedVectorType>(V->getType())->getNumElements();
        return B.CreateShuffleVector(V, createSequentialMask(0, Len, 8 - Len));
    }

    static Value *narrow(Value *V, Type *T, IRBuilder<> &B) {
        return B.CreateShuffleVector(V, createSequentialMask(0, cast<FixedVectorType>(T)->getNumElements(), 0));
    }

    static bool widenPhi(PHINode &Phi) {
        for (Value *V : Phi.incoming_values()) {
            if (auto *I = dyn_cast<Instruction>(V); I && I->isTerminator()) return false;
        }
        IRBuilder<> B(&Phi);
        PHINode *Wide = B.CreatePHI(FixedVectorType::get(B.getHalfTy(), 8), Phi.getNumIncomingValues());
        for (unsigned Index = 0; Index != Phi.getNumIncomingValues(); Index += 1) {
            BasicBlock *Block = Phi.getIncomingBlock(Index);
            // A block can be there more than once, but only with the same value.
            const int Same = Wide->getBasicBlockIndex(Block);
            if (Same != -1) {
                Wide->addIncoming(Wide->getIncomingValue(Same), Block);
                continue;
            }
            B.SetInsertPoint(Block->getTerminator());
            Wide->addIncoming(widen(Phi.getIncomingValue(Index), B), Block);
        }
        B.SetInsertPoint(&*Phi.getParent()->getFirstInsertionPt());
        Phi.replaceAllUsesWith(narrow(Wide, Phi.getType(), B));
        Phi.eraseFromParent();
        return true;
    }

    static bool widenUses(Value &V, BasicBlock &Block, BasicBlock::iterator AfterV) {
        Value *Wide = nullptr;
        for (Use &U : make_early_inc_range(V.uses())) {
            auto *User = cast<Instruction>(U.getUser());
            // `widenPhi` leaves a `phi` with the result of an `invoke` as it is.
            if (User->getParent() == &Block || isa<PHINode>(User)) continue;
            if (!Wide) {
                IRBuilder<> B(&Block, AfterV);
                Wide = widen(&V, B);
            }
            IRBuilder<> B(User);
            U.set(narrow(Wide, V.getType(), B));
        }
        return Wide != nullptr;
    }
};

char SystemZHalfVectorWorkarounds::ID = 0;
} // end anonymous namespace

void ZigLLVMRegisterWorkarounds() {
    // This can't be a global object, because LLVM's list of callbacks is one too.
    static RegisterTargetPassConfigCallback Callback([](TargetMachine &TM, PassManagerBase &, TargetPassConfig *PassConfig) {
        const Triple &T = TM.getTargetTriple();
        if (T.isWasm()) {
            // This pass creates bitcasts of vectors of `i1`.
            std::unique_ptr<Pass> ExpandReductions(createExpandReductionsPass());
            PassConfig->insertPass(ExpandReductions->getPassID(), new WasmVectorWorkarounds());
            return;
        }
        // After this one, no pass before instruction selection makes such code again.
        std::unique_ptr<Pass> Last(createCallBrPass());
        if (T.getArch() == Triple::hexagon) {
            PassConfig->insertPass(Last->getPassID(), new HexagonWorkarounds());
        } else if (T.isSystemZ()) {
            PassConfig->insertPass(Last->getPassID(), new SystemZHalfVectorWorkarounds(TM));
        }
    });
}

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

        // Binaryen cannot read line tables with discriminators, and .NET runs it on programs. Only profilers
        // use them, and Clang does not add them by default either.
        if (!options->is_debug && !target_triple.isWasm()) {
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

// Calls `on_object` for each object file in the archive.
static Error forEachElfObject(const object::Archive &archive, function_ref<Error(object::ELFObjectFileBase &)> on_object) {
    Error err = Error::success();
    for (const object::Archive::Child &child : archive.children(err)) {
        Expected<std::unique_ptr<object::Binary>> binary = child.getAsBinary();
        if (!binary) return joinErrors(std::move(err), binary.takeError());
        auto *object = dyn_cast<object::ELFObjectFileBase>(binary->get());
        if (!object) return joinErrors(std::move(err), createStringError("'" + archive.getFileName() + "' has a file that is not ELF"));
        if (Error object_err = on_object(*object)) return joinErrors(std::move(err), std::move(object_err));
    }
    return err;
}

static Error addDefinedSymbols(const object::Archive &archive, StringSet<> &names) {
    return forEachElfObject(archive, [&](object::ELFObjectFileBase &object) -> Error {
        for (const object::ELFSymbolRef symbol : object.symbols()) {
            Expected<uint32_t> flags = symbol.getFlags();
            if (!flags) return flags.takeError();
            if (!(*flags & object::SymbolRef::SF_Global) || (*flags & object::SymbolRef::SF_Undefined)) continue;
            Expected<StringRef> name = symbol.getName();
            if (!name) return name.takeError();
            names.insert(*name);
        }
        return Error::success();
    });
}

// Makes weak references to these symbols strong, in the memory of the object file.
template <class ELFT>
static Error requireSymbols(const object::ELFObjectFile<ELFT> &object, const StringSet<> &names) {
    for (const object::ELFSymbolRef symbol : object.symbols()) {
        Expected<const typename ELFT::Sym *> elf_symbol = object.getSymbol(symbol.getRawDataRefImpl());
        if (!elf_symbol) return elf_symbol.takeError();
        if (!(*elf_symbol)->isUndefined() || (*elf_symbol)->getBinding() != ELF::STB_WEAK) continue;
        Expected<StringRef> name = symbol.getName();
        if (!name) return name.takeError();
        if (names.contains(*name)) const_cast<typename ELFT::Sym *>(*elf_symbol)->setBinding(ELF::STB_GLOBAL);
    }
    return Error::success();
}

static Error separateLibCFromTsan(const char *tsan_in, const char *tsan_out, const char *const *libc_in,
    const char *const *libc_out, size_t libc_len, StringRef prefix, const StringSet<> &shared_names)
{
    struct Input {
        std::unique_ptr<WritableMemoryBuffer> buffer;
        std::unique_ptr<object::Archive> archive;
    };
    const auto open = [](const char *path) -> Expected<Input> {
        ErrorOr<std::unique_ptr<WritableMemoryBuffer>> buffer = WritableMemoryBuffer::getFile(path);
        if (!buffer) return createFileError(path, buffer.getError());
        Expected<std::unique_ptr<object::Archive>> archive = object::Archive::create((*buffer)->getMemBufferRef());
        if (!archive) return createFileError(path, archive.takeError());
        return Input{std::move(*buffer), std::move(*archive)};
    };

    Expected<Input> tsan = open(tsan_in);
    if (!tsan) return tsan.takeError();
    StringSet<> tsan_names;
    if (Error err = addDefinedSymbols(*tsan->archive, tsan_names)) return err;

    SmallVector<Input, 2> libc;
    StringSet<> libc_names;
    for (size_t i = 0; i < libc_len; i += 1) {
        Expected<Input> input = open(libc_in[i]);
        if (!input) return input.takeError();
        if (Error err = addDefinedSymbols(*input->archive, libc_names)) return err;
        libc.push_back(std::move(*input));
    }

    objcopy::ConfigManager config;
    StringSet<> real_names;
    for (const StringRef name : libc_names.keys()) {
        if (!tsan_names.contains(name) || shared_names.contains(name)) continue;
        config.Common.SymbolsToRename[name] = real_names.insert((prefix + name).str()).first->getKey();
    }
    for (size_t i = 0; i < libc_len; i += 1) {
        config.Common.InputFilename = libc_in[i];
        config.Common.OutputFilename = libc_out[i];
        if (Error err = objcopy::executeObjcopyOnArchive(config, *libc[i].archive)) return err;
    }

    if (Error err = forEachElfObject(*tsan->archive, [&](object::ELFObjectFileBase &object) -> Error {
        if (const auto *elf64le = dyn_cast<object::ELF64LEObjectFile>(&object)) return requireSymbols(*elf64le, real_names);
        if (const auto *elf64be = dyn_cast<object::ELF64BEObjectFile>(&object)) return requireSymbols(*elf64be, real_names);
        return createStringError("the thread sanitizer needs a 64-bit target");
    })) return err;
    std::error_code ec;
    raw_fd_ostream out(tsan_out, ec, sys::fs::OF_None);
    if (ec) return createFileError(tsan_out, ec);
    out.write(tsan->buffer->getBufferStart(), tsan->buffer->getBufferSize());
    out.close();
    if (out.has_error()) {
        ec = out.error();
        out.clear_error();
        return createFileError(tsan_out, ec);
    }
    return Error::success();
}

bool ZigLLVMSeparateLibCFromTsan(const char *tsan_in, const char *tsan_out, const char *const *libc_in,
    const char *const *libc_out, size_t libc_len, const char *prefix, const char *const *shared_names_ptr,
    size_t shared_names_len, char **error_message)
{
    StringSet<> shared_names;
    for (size_t i = 0; i < shared_names_len; i += 1) shared_names.insert(shared_names_ptr[i]);
    if (Error err = separateLibCFromTsan(tsan_in, tsan_out, libc_in, libc_out, libc_len, prefix, shared_names)) {
        *error_message = strdup(toString(std::move(err)).c_str());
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
    void (*on_symbol)(void *context, const ZigLLVMBitcodeSymbol *symbol), bool *has_tls, char **error_message)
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

    if (has_tls != nullptr) {
        Expected<object::IRSymtabFile> all =
            object::readIRSymtab(MemoryBufferRef(StringRef(bytes_ptr, bytes_len), "bitcode"));
        if (!all) {
            *error_message = strdup(toString(all.takeError()).c_str());
            return true;
        }
        *has_tls = any_of(all->TheReader.symbols(), [](const auto &symbol) { return symbol.isTLS(); });
    }
    return false;
}

bool ZigLLVMRunLto(const ZigLLVMLtoInput *inputs_ptr, size_t inputs_len, const char *cpu,
    const char *features, unsigned opt_level, ZigLLVMLtoReloc reloc, bool wasm_exceptions, void *context,
    void (*on_object)(void *context, const char *bytes_ptr, size_t bytes_len), char **error_message)
{
    ZigLLVMRegisterWorkarounds();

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
    ZigLLVMRegisterWorkarounds();
    std::vector<const char *> args(argv, argv + argc);
    return lld::elf::link(args, llvm::outs(), llvm::errs(), can_exit_early, disable_output);
}

bool ZigLLDLinkWasm(int argc, const char **argv, bool can_exit_early, bool disable_output) {
    ZigLLVMRegisterWorkarounds();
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


