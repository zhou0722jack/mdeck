#!/usr/bin/env python3
"""Production-source regression for WOW64 syscall parking; no Wine, FEX JIT or guest runs.

On a device, a desktop client's 32-bit processes kept 30 code-buffer generations
(720 MB of the 896 MB pool) alive, because a WOW64 thread blocked in a syscall has a return
address into its generation and the code-buffer sweeper never saw WOW64 threads. A thread then
died at the out-of-pool fault holding FEX's shared lock and the process hung.

Part A checks the non-returning syscall branch, dispatcher refill and RIP lookup,
park/unpark placement and thread registration. Part B compiles the production
IosWowPark/IosWowUnpark/IosWowSyscallC against a fake sweeper and nested callbacks.
"""
from pathlib import Path
import re, subprocess, tempfile
root = Path(__file__).resolve().parents[2]
mod = (root / "FEX/Source/Windows/WOW64/Module.cpp").read_text()
cpu = (root / "FEX/FEXCore/Source/Interface/Core/CPUBackend.cpp").read_text()
branch = (root / "FEX/FEXCore/Source/Interface/Core/JIT/BranchOps.cpp").read_text()
opd = (root / "FEX/FEXCore/Source/Interface/Core/OpcodeDispatcher.cpp").read_text()
dispatcher = (root / "FEX/FEXCore/Source/Interface/Core/Dispatcher/Dispatcher.cpp").read_text()


def function(source, start):
    a = source.index(start); b = source.index("{", a); depth = 1; c = b + 1
    while depth:
        depth += (source[c] == "{") - (source[c] == "}"); c += 1
    return source[a:c]

# ---- Part A: invariants
syscall_op = function(branch, "DEF_OP(Syscall)")
# The syscall ends its block. No link back into the old generation may survive.
assert syscall_op.index("SpillStaticRegs(TMP1)") < syscall_op.index("Pointers.ThreadDispatchSyscallHandler") < syscall_op.index("br(TMP1);")
assert "blr(" not in syscall_op
tail = dispatcher[dispatcher.index("ThreadDispatchSyscallHandler = GetCursorAddress<uint64_t>();"):]
tail = tail[:tail.index("\n  }\n")]
order = ["str(ARMEmitter::XReg::x0, STATE, offsetof(FEXCore::Core::CpuStateFrame, InSyscallInfo))",
         "Pointers.SyscallHandlerObj", "Pointers.SyscallHandlerFunc", "blr(ARMEmitter::Reg::r3)",
         "FillStaticRegs(", "str(ARMEmitter::XReg::zr, STATE, offsetof(FEXCore::Core::CpuStateFrame, InSyscallInfo))",
         "State.rip", "State.L1Pointer", "Way < LookupCache::L1_WAYS", "sub(TMP1, TMP1, TMP3)",
         "TMP1, &LoopTop)", "TMP1, &NextWay)", "br(TMP2)"]
positions = [tail.index(op) for op in order]
assert "GenerateIndirectRuntimeCall<uint64_t, void*, void*, void*>(ARMEmitter::Reg::r3)" in tail[positions[2]:positions[3]]
assert positions == sorted(positions) and "ret(" not in tail, "resume through current RIP even after migration"
base = (root / "FEX/FEXCore/Source/Interface/Core/X86Tables/BaseTables.cpp").read_text()
assert "*reinterpret_cast<uint32_t*>(Addr) = 0x2ecd2ecd;" in mod, "the WOW64 bridges are int 0x2e"
assert re.search(r'\{0xCD, 1, X86InstInfo\{"INT",\s+TYPE_INST, FLAGS_NO_OVERLAY \| FLAGS_BLOCK_END', base), "INT ends the block"
intop = function(opd, "void OpDispatchBuilder::INTOp(")
assert re.search(r"SYSCALL_LITERAL = 0x2E;\s*if \(Literal == SYSCALL_LITERAL\) \{[^}]*SyscallOp\(Op, false\);", intop), "int 0x2e is a syscall on WOW64"
impl = function(mod, "static void HandleSyscallImpl(")
for call in ["WineUnixCall(", "Wow64SystemServiceEx("]:
    i = impl.index(call)
    before, after = impl[:i], impl[i:]
    assert before.rindex("IosWowPark(TD);") > before.rindex("Context::UnlockJITContext(TLS);"), f"park after unlock for {call}"
    assert after.index("IosWowUnpark(TD);") < after.index("Context::LockJITContext(TLS);"), f"unpark before lock for {call}"
init = function(mod, "void BTCpuThreadInit()")
assert "IosWowSweepEnabled()" in init and "Pointers.SyscallHandlerFunc = reinterpret_cast<uint64_t>(&IosWowSyscallC)" in init \
    and "IosSweepRegisterThreadEx(Thread, &TD->IosInSim, &TD->IosMigrated)" in init, "thread registration"
term = function(mod, "void BTCpuThreadTerm(")
assert term.index("IosSweepUnregisterThread(ThreadState)") < term.index("delete GetFrontendThreadData(ThreadState)"), "unregister before free"
sim = function(mod, 'extern "C" void BTCpuSimulateImpl(')
assert sim.index("IosWowUnpark(") < sim.index("ExecuteThread("), "simulation entry unparks"
assert "case 1:" in cpu and "*Snap[i].Migrated = 1;" in cpu and "IosSweepRegisterThreadEx(Thread, InSimPtr, nullptr);" in cpu, "sweeper flags moves"
print("PASS: non-returning syscall, dispatcher lookup, park/unpark placement, registration and sweeper flag invariants")

# ---- Part B: behaviour of the production parking code
td = mod[mod.index("struct FrontendThreadData {"):mod.index("class WowSyscallHandler;")]
park = function(mod, "static bool IosWowSweepEnabled()") + "\n" + function(mod, "static void IosWowPark(") + "\n" + function(mod, "static void IosWowUnpark(")
resume = function(mod, 'extern "C" void IosWowSyscallC(')
code = r"""
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cassert>
namespace LogMan::Msg { template <typename... T> void EFmt(const char*, T...) { std::fputs("log\n", stderr); } }
namespace FEXCore::Core {
  struct InternalThreadState { void* FrontendPtr; };
  struct CpuStateFrame { struct { uint64_t rip; } State; uint64_t ReturningStackLocation; };
}
namespace FEXCore::HLE {
  struct SyscallHandler { virtual void HandleSyscall(FEXCore::Core::CpuStateFrame*) = 0; };
}
""" + td + r"""
static FEXCore::Core::InternalThreadState g_thread;
struct TLSStub { FEXCore::Core::InternalThreadState* ThreadState() const { return &g_thread; } };
static TLSStub GetTLS() { return {}; }
static FrontendThreadData* GetFrontendThreadData(FEXCore::Core::InternalThreadState* T) { return static_cast<FrontendThreadData*>(T->FrontendPtr); }
extern "C" uint64_t IosCodeBufferSweepGate;
uint64_t IosCodeBufferSweepGate = 0;
""" + park.replace('__asm volatile("yield");', 'std::atomic_signal_fence(std::memory_order_seq_cst);') + "\n" + resume + r"""
// A fake handler: HandleSyscallImpl's park/unpark around the "blocking call", with a sweeper
// that moves the thread whenever it sees it parked, and optional nested callbacks.
struct Handler : FEXCore::HLE::SyscallHandler {
  void (*Blocking)() = nullptr;
  void HandleSyscall(FEXCore::Core::CpuStateFrame*) override {
    auto* TD = GetFrontendThreadData(&g_thread);
    IosWowPark(TD);
    if (Blocking) Blocking();
    IosWowUnpark(TD);
  }
};
static int sweeps_moved;
static void sweep(FrontendThreadData* TD) {           // IosMaybeSweepCodeBuffers, one target
  IosCodeBufferSweepGate = 1;
  if (TD->IosInSim == 0) { TD->IosMigrated = 1; sweeps_moved++; }
  IosCodeBufferSweepGate = 0;
}
int main(int argc, char** argv) {
  static FrontendThreadData TD; g_thread.FrontendPtr = &TD;
  if (argc > 1) setenv("MADEIRA_WOW_SYSCALL_SWEEP", "0", 1);
  TD.IosSweepRegistered = IosWowSweepEnabled();
  static FEXCore::Core::CpuStateFrame F {};
  F.State.rip = 0x401000;
  Handler H;
  auto call = [&] {
    IosWowSyscallC(&H, &F);
    assert(TD.IosInSim && !TD.IosMigrated && !TD.IosSyscallDepth && !TD.IosSyscallArmed);
  };
  if (argc > 1) {
    H.Blocking = [] { assert(TD.IosInSim && !TD.IosSyscallArmed); sweep(&TD); };
    call(); assert(!sweeps_moved);
    std::puts("off"); return 0;
  }
  // Moved while blocked: the handler's new RIP survives for the dispatcher.
  H.Blocking = [] {
    assert(!TD.IosInSim); sweep(&TD); assert(TD.IosMigrated);
    F.State.rip = 0x402000;
  };
  call(); assert(sweeps_moved == 1 && F.State.rip == 0x402000);
  H.Blocking = [] { assert(!TD.IosInSim); };
  call(); assert(sweeps_moved == 1);
  // Re-entry unparks. A nested call cannot migrate or lose the outer move.
  H.Blocking = [] {
    sweep(&TD);
    IosWowUnpark(&TD);
    Handler inner;
    inner.Blocking = [] {
      assert(TD.IosInSim && !TD.IosSyscallArmed && TD.IosSyscallDepth == 2);
      sweep(&TD);
    };
    IosWowSyscallC(&inner, &F);
    assert(TD.IosMigrated && TD.IosSyscallArmed && TD.IosSyscallDepth == 1);
  };
  call(); assert(sweeps_moved == 2);
  // A stale dispatcher SP cannot become a return target. Depth, not SP,
  // controls parking in the new dispatcher.
  F.ReturningStackLocation = 0x3000;
  TD.IosSyscallDepth = 1;
  H.Blocking = [] { assert(TD.IosInSim && !TD.IosSyscallArmed); sweep(&TD); };
  IosWowSyscallC(&H, &F);
  assert(TD.IosSyscallDepth == 1 && sweeps_moved == 2 && F.ReturningStackLocation == 0x3000);
  TD.IosSyscallDepth = 0;
  // A non-returning callback leaves depth behind. The outer call restores it.
  H.Blocking = [] { TD.IosSyscallDepth = 7; };
  call();
  H.Blocking = [] { sweep(&TD); };
  call(); assert(F.ReturningStackLocation == 0x3000 && F.State.rip == 0x402000);
  std::printf("on moved=%d\n", sweeps_moved);
  return 0;
}
"""
with tempfile.TemporaryDirectory() as tmp:
    c = Path(tmp)/"check.cpp"; exe = Path(tmp)/"check"; c.write_text(code)
    subprocess.run(["c++", "-std=c++20", "-O1", "-g", "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                    "-no-pie", str(c), "-o", str(exe)], check=True)
    on = subprocess.run([str(exe)], check=True, capture_output=True, text=True)
    assert "on moved=3" in on.stdout, on.stdout + on.stderr
    off = subprocess.run([str(exe), "rollback"], check=True, capture_output=True, text=True)
    assert "off" in off.stdout
    print("PASS: outer calls park and preserve RIP, nested calls stay pinned, depth is restored, rollback never parks")
