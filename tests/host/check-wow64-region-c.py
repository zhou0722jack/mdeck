#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Test the applied Madeira FEX patch stack (including 0058 Region C + 0031 pool holes),
actual allocator and atomic alias helper; no IPA or Wine execution."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches_dir = root / 'build/fex-patches'
patch = patches_dir / '0058-ios-wow64-region-c.patch'
assert patch.is_file(), f'Missing {patch}'
native = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
assert 'int low_ok = ios_jit_low_size_global != 0;' in native
assert 'int low_ok = ios_jit_low_size_global && !ios_wow_base();' not in native
assert '"build/fex-patches/**"' in (root / 'tools/build/runtime-components.json').read_text()


def find_submodule(name: str) -> Path:
    direct = root / name
    if (direct / '.git').exists() or (direct / 'FEXCore').exists():
        return direct
    common = Path(subprocess.check_output(
        ['git', '-C', str(root), 'rev-parse', '--git-common-dir'], text=True).strip())
    if not common.is_absolute():
        common = (root / common).resolve()
    cand = common.parent / name
    assert (cand / '.git').exists() or (cand / 'FEXCore').exists(), f'Missing {name} submodule'
    return cand


def patch_touched_existing_files(patch_files):
    names = set()
    for p in patch_files:
        for m in re.finditer(r'^--- a/([^\t\r\n]+)', p.read_text(encoding='utf-8', errors='replace'), re.M):
            names.add(m.group(1))
    return sorted(names)


memory_api = r'''
#pragma once
#include <stddef.h>
#include <stdint.h>
using DWORD = unsigned long;
constexpr DWORD MEM_COMMIT=0x1000, MEM_RESERVE=0x2000, MEM_TOP_DOWN=0x100000, MEM_RELEASE=0x8000, MEM_DECOMMIT=0x4000;
constexpr DWORD PAGE_NOACCESS=1, PAGE_READONLY=2, PAGE_READWRITE=4, PAGE_EXECUTE_READ=0x20, PAGE_EXECUTE_READWRITE=0x40;
constexpr unsigned MemExtendedParameterAddressRequirements=1, MemExtendedParameterAttributeFlags=5;
constexpr uint64_t MEM_EXTENDED_PARAMETER_EC_CODE=0x40;
struct MEM_ADDRESS_REQUIREMENTS { void* LowestStartingAddress; void* HighestEndingAddress; size_t Alignment; };
struct MEM_EXTENDED_PARAMETER { unsigned Type {}; union { void* Pointer; uint64_t ULong64; }; };
struct MEMORY_BASIC_INFORMATION { DWORD Protect; };
void* VirtualAlloc2(void*,void*,size_t,DWORD,DWORD,MEM_EXTENDED_PARAMETER*,unsigned);
int VirtualFree(void*,size_t,DWORD);
void* VirtualAlloc(void*,size_t,DWORD,DWORD);
size_t VirtualQuery(void*,MEMORY_BASIC_INFORMATION*,size_t);
int VirtualProtect(void*,size_t,DWORD,DWORD*);
'''

harness = r'''
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stddef.h>
#include <limits.h>
#include <FEXCore/Utils/AllocatorHooks.h>
#include <FEXCore/Utils/DualMap.h>
using FEXCore::Allocator::IOSJIT::Range;
namespace JIT = FEXCore::Allocator::IOSJIT;
constexpr uintptr_t RX=0x148000000ULL, RW=0x7026c94000ULL, C=0x1218e4000ULL;
constexpr size_t PoolSize=0x38000000ULL, CSize=0x1e71c000ULL;
namespace FEXCore::Allocator {
extern "C" {
uintptr_t ios_fex_band_base=0x7c00000000ULL, ios_fex_band_end=0x8000000000ULL;
#ifndef ARCHITECTURE_arm64ec
uintptr_t ios_fex_jit_pool_rx=RX, ios_fex_jit_pool_end=RX+PoolSize;
IOSJIT::Range ios_fex_jit_low_region {};
#endif
}
}
namespace FEXCore::DualMap { int64_t WriteOffset=RW-RX; }
static void* nextAllocation;
static unsigned released;
void* VirtualAlloc2(void*,void*,size_t,DWORD,DWORD protection,MEM_EXTENDED_PARAMETER* parameters,unsigned count) {
  assert(protection==PAGE_EXECUTE_READWRITE && count==1 && parameters->ULong64==MEM_EXTENDED_PARAMETER_EC_CODE);
  return nextAllocation;
}
int VirtualFree(void*,size_t,DWORD flags) { assert(flags==MEM_RELEASE); ++released; return 1; }
extern "C" uint64_t IosMonoResolveRW(uint64_t address,uint64_t) {
  return address==0x7400000000ULL ? 0x7500000000ULL : 0;
}
ATOMIC_HELPER
int main(int argc,char**) {
  const bool withC=argc==1;
  setenv("WINE_IOS_JIT_RX","148000000",1);
  setenv("WINE_IOS_JIT_SIZE","38000000",1);
  setenv("WINE_IOS_JIT_RW","7026c94000",1);
  setenv("WINE_IOS_JIT_HOLE","10000000:14000000",1);
  unsetenv("WINE_IOS_JIT_HOLE2");
  if(withC) setenv("WINE_IOS_JIT_TAIL_REGION","1218e4000:1e71c000",1);
  else unsetenv("WINE_IOS_JIT_TAIL_REGION");
  const Range mainRange{RX,PoolSize};
  Range low;
  assert(JIT::ParseLow("1218e4000:1e71c000",mainRange,RW,low) && low.Base==C && low.Size==CSize);
  assert(JIT::ParseLow("0x1218e4000:0x1e71c000",mainRange,RW,low));
  const char* const bads[] = {
    "1218e4001:1e71c000","1218e4000:1e71c001","1218e4000:1000",
    "1218e4000:1e71c000junk","1218e4000:","1218e4000","-1:1000000",
    "1218e4000:ffffffffffffffff","ffffffffffffc000:1000000",
    "148000000:1000000","147000000:2000000","12345678901234567:1000000"
  };
  for(size_t i = 0; i < sizeof(bads)/sizeof(bads[0]); ++i) {
    assert(!JIT::ParseLow(bads[i],mainRange,RW,low) && !low.Base && !low.Size);
  }
  assert(!JIT::ParseLow("1218e4000:1e71c000",mainRange,1,low));
  assert(JIT::ParseLow(nullptr,mainRange,RW,low) && !low.Size);
  assert(JIT::ParseLow("",mainRange,RW,low) && !low.Size);
  assert(JIT::ParseLow(withC ? "1218e4000:1e71c000" : nullptr,mainRange,RW,low));
#ifndef ARCHITECTURE_arm64ec
  FEXCore::Allocator::ios_fex_jit_low_region=low;
#endif
  assert(mainRange.Contains(RX,PoolSize) && mainRange.Contains(RX+PoolSize-1,1));
  assert(!mainRange.Contains(RX+PoolSize,1) && !mainRange.Contains(RX+PoolSize-1,2));
  assert(!mainRange.Contains(RX,0) && !mainRange.Contains(RX,SIZE_MAX));
  assert(!JIT::Allowed(mainRange,low,0x140000000ULL,0x4000)); // executable window
  assert(!JIT::Allowed(mainRange,low,RW,0x4000)); // writable view is not executable code
  assert(!JIT::Allowed(mainRange,low,C,static_cast<size_t>(RX-C)+0x4000)); // spans C/window/main
  assert(!JIT::Allowed(mainRange,low,UINTPTR_MAX-0x3fff,0x8000));
  auto allocate=[](uintptr_t address,size_t bytes) {
    nextAllocation=reinterpret_cast<void*>(address);
    return FEXCore::Allocator::VirtualAlloc(bytes,true);
  };
  assert(allocate(RX,0x4000)==reinterpret_cast<void*>(RX));
  if(withC) assert(allocate(C,0x8000000)==reinterpret_cast<void*>(C));
#ifndef ARCHITECTURE_arm64ec
  unsigned before=released;
  if(!withC) assert(!allocate(C,0x4000));
  assert(!allocate(0x140000000ULL,0x4000));
  assert(!allocate(C+CSize-0x4000,0x8000));
  assert(!allocate(RX+PoolSize-0x4000,0x8000));
  assert(!allocate(UINTPTR_MAX-0x3fff,0x8000));
  assert(released==before+(withC?4:5));
#endif
  // Main pool, Region C, pool hole (0031), anonymous alias, and boundary checks:
  assert(IosAtomicWritableAlias(RX,16)==RW);
  assert(IosAtomicWritableAlias(RX+0x10000000ULL,16)==RX+0x10000000ULL); // inside WINE_IOS_JIT_HOLE -> excluded
  assert(IosAtomicWritableAlias(RX+0x10000000ULL-8,16)==RX+0x10000000ULL-8); // crosses into hole -> excluded
  assert(IosAtomicWritableAlias(RX+0x14000000ULL,16)==RW+0x14000000ULL); // past hole -> aliased
  assert(IosAtomicWritableAlias(C,16)==(withC?C+(RW-RX):C));
  assert(IosAtomicWritableAlias(C+CSize-8,16)==C+CSize-8);
  assert(IosAtomicWritableAlias(RX+PoolSize-8,16)==RX+PoolSize-8);
  assert(IosAtomicWritableAlias(0x140000000ULL,16)==0x140000000ULL);
  assert(IosAtomicWritableAlias(0x7400000000ULL,16)==0x7500000000ULL);
  assert(IosAtomicWritableAlias(UINTPTR_MAX-7,16)==UINTPTR_MAX-7);
  puts(withC ? "PASS: C accepted, main retained, pool hole/window/RW/overflow rejected, atomic aliases bounded"
             : "PASS: C absent keeps main-pool allocation, pool hole exclusion, and anonymous-alias fallback");
}
'''


def maybe_create_freestanding_cxx_shims(cxx, shim_dir):
    probe = shim_dir / 'probe.cpp'
    probe.write_text('#include <cstdint>\n#include <limits>\nint main(){return 0;}\n')
    r = subprocess.run([cxx, '-std=c++20', '-fsyntax-only', str(probe)], capture_output=True)
    probe.unlink()
    if r.returncode == 0:
        return []
    # Minimal Linux hosts without libstdc++-dev: provide freestanding C++ wrappers over C headers.
    (shim_dir / 'cstddef').write_text('#pragma once\n#include <stddef.h>\nnamespace std { using ::size_t; using ::ptrdiff_t; }\n')
    (shim_dir / 'cstdint').write_text('#pragma once\n#include <stdint.h>\nnamespace std { using ::uintptr_t; using ::uint64_t; using ::int64_t; using ::uint32_t; }\n')
    (shim_dir / 'cstring').write_text('#pragma once\n#include <string.h>\nnamespace std { using ::memcpy; using ::memset; }\n')
    (shim_dir / 'new').write_text('#pragma once\n#include <stddef.h>\nnamespace std { enum class align_val_t : size_t {}; struct nothrow_t {}; }\n')
    (shim_dir / 'limits').write_text(
        '#pragma once\n#include <stdint.h>\nnamespace std {\n'
        'template<class T> struct numeric_limits;\n'
        'template<> struct numeric_limits<uintptr_t> { static constexpr uintptr_t max() noexcept { return UINTPTR_MAX; } };\n'
        '}\n'
    )
    return ['-isystem', str(shim_dir)]


fex_repo = find_submodule('FEX')
all_patches = sorted(patches_dir.glob('*.patch'))
assert patch in all_patches

with tempfile.TemporaryDirectory(prefix='mdeck-wow64-c-') as tmp:
    folder = Path(tmp)
    fex_work = folder / 'FEX'
    fex_work.mkdir()
    subprocess.run(['git', 'init', '-q', str(fex_work)], check=True)
    needed = set(patch_touched_existing_files(all_patches))
    needed.update(['FEXCore/include/FEXCore/Utils/DualMap.h'])
    for name in sorted(needed):
        destination = fex_work / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(subprocess.check_output(['git', '-C', str(fex_repo), 'show', 'HEAD:' + name]))

    patch_copy = folder / 'build/fex-patches'
    shutil.copytree(patches_dir, patch_copy)
    subprocess.run(['bash', str(patch_copy / 'apply.sh')], check=True)
    subprocess.run(['bash', str(patch_copy / 'apply.sh'), '--check'], check=True)

    hooks = (fex_work / 'FEXCore/include/FEXCore/Utils/AllocatorHooks.h').read_text()
    module = (fex_work / 'Source/Windows/WOW64/Module.cpp').read_text()
    assert 'IOSJIT::Allowed(Main, ios_fex_jit_low_region, Addr, Size)' in hooks
    assert module.index('IOSJIT::ParseLow(low_env') < module.index('CTX->InitCore();')
    assert 'invalid region C; JIT initialization refused' in module
    arm = (fex_work / 'FEXCore/Source/Utils/ArchHelpers/Arm64.cpp').read_text()
    start = arm.index('static uint64_t IosAtomicWritableAlias(')
    end = arm.index('\n}\n#endif', start) + 2
    atomic = arm[start:end]
    assert 'WINE_IOS_JIT_HOLE' in atomic and 'WINE_IOS_JIT_TAIL_REGION' in atomic

    include = folder / 'include'
    deps = include / 'FEXCore/Utils'
    deps.mkdir(parents=True)
    (deps / 'CompilerDefs.h').write_text('#pragma once\n#define FEX_DEFAULT_VISIBILITY\n')
    (deps / 'EnumOperators.h').write_text('#pragma once\n#define FEX_DEF_NUM_OPS(T) constexpr T operator|(T a,T b) { return static_cast<T>(static_cast<unsigned>(a)|static_cast<unsigned>(b)); }\n')
    (deps / 'LogManager.h').write_text('#pragma once\nnamespace LogMan::Msg { template<class... T> void EFmt(const char*,T...) {} }\n#define LOGMAN_MSG_A_FMT(...) ((void)0)\n')
    (include / 'memoryapi.h').write_text(memory_api)
    for name in ['IOSJITRegions.h', 'DualMap.h', 'AllocatorHooks.h']:
        (deps / name).write_bytes((fex_work / 'FEXCore/include/FEXCore/Utils' / name).read_bytes())

    program = folder / 'Check.cpp'
    program.write_text(harness.replace('ATOMIC_HELPER', atomic))

    shim_dir = folder / 'cxx-shims'
    shim_dir.mkdir()
    use_xcrun = sys.platform == 'darwin' and shutil.which('xcrun') is not None
    cxx = shutil.which('clang++') or shutil.which('c++') or shutil.which('g++')
    cc = shutil.which('clang') or shutil.which('cc') or shutil.which('gcc')
    shim_flags = [] if use_xcrun else maybe_create_freestanding_cxx_shims(cxx, shim_dir)

    for architecture in ['wow64', 'arm64ec']:
        binary = folder / architecture
        obj = folder / (architecture + '.o')
        arch_flag = ['-DARCHITECTURE_arm64ec'] if architecture == 'arm64ec' else []
        if use_xcrun:
            subprocess.run(['xcrun', 'clang++', '-std=c++20', '-O1', '-g', '-D_WIN32', '-DFEX_IOS_HOST',
                            '-fsanitize=address,undefined', '-fno-sanitize-recover=all',
                            '-I', str(include), *arch_flag, str(program), '-o', str(binary)], check=True)
        else:
            subprocess.run([cxx, '-std=c++20', '-O1', '-g', '-fno-exceptions', '-fno-rtti',
                            '-fno-threadsafe-statics', '-D_WIN32', '-DFEX_IOS_HOST',
                            '-fsanitize=address,undefined', '-fno-sanitize-recover=all',
                            *shim_flags, '-I', str(include), *arch_flag, '-c', str(program), '-o', str(obj)], check=True)
            subprocess.run([cc, '-fsanitize=address,undefined', str(obj), '-o', str(binary)], check=True)
        subprocess.run([str(binary)], check=True)
        subprocess.run([str(binary), 'without-C'], check=True)

    subprocess.run(['bash', str(patch_copy / 'apply.sh'), '--revert'], check=True)

print(f'PASS: full {len(all_patches)}-patch FEX stack + actual patched allocator/atomic helper (Region C + 0031 holes) in both compile branches')
