#!/usr/bin/env python3
"""Compile the FEX-2611 frame API against the pinned declarations without running guest code."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
fex = root / "FEX/FEXCore/include/FEXCore"
bridge = (root / "app/Madeira/FEXBridge.mm").read_text()
handler = (fex / "HLE/SyscallHandler.h").read_text()
context = (fex / "Core/Context.h").read_text()
create = next(line.strip() for line in context.splitlines() if " CreateThread(" in line)
features = (fex / "Core/HostFeatures.h").read_text()
source = r'''
#include <cassert>
#include <atomic>
#include <csetjmp>
#include <cstdint>
#include <cstring>
#include <optional>
#include <sys/mman.h>
#include <vector>
#include <FEXCore/Core/X86Enums.h>
namespace fextl { using std::vector; }
namespace FEXCore {
struct ExecutableFileSectionInfo {};
namespace Core {
struct CPUState { uint64_t rip{}, gregs[16]{}; };
struct InternalThreadState;
struct CpuStateFrame { CPUState State; InternalThreadState *Thread; };
struct InternalThreadState { CpuStateFrame *CurrentFrame; int InterruptFaultPage; };
}
}
static void fex_log(const char *, ...) {}
''' + features[features.index('namespace FEXCore {'):] + '\n' + handler[handler.index('namespace FEXCore::Context {'):] + r'''
#define FEX_DEFAULT_VISIBILITY
struct ContextAPI {
''' + create + r'''
};
struct Context : ContextAPI {
    FEXCore::Core::CpuStateFrame frame{};
    FEXCore::Core::InternalThreadState thread{&frame,0};
    FEXCore::Core::InternalThreadState *CreateThread(const FEXCore::Core::CPUState *state) override {
        assert(!state); frame.Thread = &thread; return &thread;
    }
};
''' + bridge[bridge.index("static jmp_buf g_exit_jmp;"):bridge.index("std::atomic<int> iOSSyscallHandler::syscall_count{0};")] + r'''
std::atomic<int> iOSSyscallHandler::syscall_count{0};
int main() {
    using namespace FEXCore::X86State;
    Context ctx;
    ContextAPI *g_ctx=&ctx;
    const uint64_t code_addr=0x100001234ULL, stack_addr=0x100002000ULL;
''' + bridge[bridge.index('    auto *Thread = g_ctx->CreateThread('):bridge.index('    if (!Thread) {', bridge.index('    auto *Thread = g_ctx->CreateThread('))] + r'''
    auto &s=Thread->CurrentFrame->State;
    assert(s.rip==code_addr && s.gregs[REG_RSP]==stack_addr);
    iOSSyscallHandler h;
    FEXCore::HLE::SyscallHandler *api=&h;
    s.gregs[REG_RAX]=1; s.gregs[REG_RDI]=1;
    s.gregs[REG_RSI]=reinterpret_cast<uintptr_t>("test"); s.gregs[REG_RDX]=4;
    api->HandleSyscall(&ctx.frame);
    assert(s.gregs[REG_RAX]==4 && s.rip==code_addr+2);
    s.gregs[REG_RAX]=1; s.gregs[REG_RDI]=3;
    api->HandleSyscall(&ctx.frame);
    assert(s.gregs[REG_RAX]==uint64_t(-1) && s.rip==code_addr+4);
    s.gregs[REG_RAX]=0xffff;
    api->HandleSyscall(&ctx.frame);
    assert(s.gregs[REG_RAX]==uint64_t(-38) && s.rip==code_addr+6 && h.syscall_count.load()==3);
''' + bridge[bridge.index("    FEXCore::HostFeatures Features{};"):bridge.index('    Features.CPUMIDRs.resize(')] + r'''
    assert(Features.DCacheSize()==64 && !Features.SupportsSVE() && !Features.SupportsAVX());
}
'''
with tempfile.TemporaryDirectory() as tmp:
    out = Path(tmp) / 'bridge'
    subprocess.run([os.environ.get("CXX", "clang++"), "-std=c++20", "-I", str(fex.parent),
                    "-Wall", "-Werror", "-x", "c++", "-", "-o", str(out)], input=source, text=True, check=True)
    subprocess.run([str(out)], check=True)
print("PASS FEX pinned handler, feature and thread APIs, frame initialization and RAX/RIP results")
