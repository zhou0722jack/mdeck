#!/usr/bin/env python3
"""Host verification of the applied 55-patch FEX stack and FEX-2611.1's native
2-way set-associative L1 lookup cache (L1_WAYS=2 on FEX_IOS_HOST, superseding
the legacy 1-way XOR index patch 0004-ios-l1-cache-index.patch).
"""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
patches = root / 'build/fex-patches'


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
        # Strip optional unified-diff tab + timestamp suffix (e.g. patches 0006, 0056).
        for m in re.finditer(r'^--- a/([^\t\r\n]+)', p.read_text(encoding='utf-8', errors='replace'), re.M):
            names.add(m.group(1))
    return sorted(names)


def method(text, signature):
    start = text.index(signature)
    clean = re.sub(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"',
                   lambda m: ''.join('\n' if c == '\n' else ' ' for c in m[0]), text, flags=re.S)
    pos = clean.index('{', start)
    indent = re.match(r'[ \t]*', signature)[0]
    ending = re.search(r'(?m)^' + re.escape(indent) + r'\}', clean[pos + 1:])
    assert ending, signature
    end = pos + 1 + ending.end()
    return text[start:end]


def has_cxx_stdlib(cxx, folder):
    probe = folder / 'probe.cpp'
    probe.write_text('#include <vector>\n#include <map>\n#include <bit>\nint main(){std::vector<int> v{1};return v[0]-1;}\n')
    r = subprocess.run([cxx, '-std=c++20', str(probe), '-o', str(folder / 'probe')],
                       capture_output=True, text=True)
    return r.returncode == 0


fixture = r'''
#include <algorithm>
#include <atomic>
#include <cassert>
#include <bit>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <optional>
#include <set>
#include <span>
#include <vector>
#define FEX_IOS_HOST 1
#define _WIN32 1
#define FEXCORE_PROFILE_INSTANT_INCREMENT(...) ((void)0)
namespace LogMan::Msg { template<class... T> void EFmt(const char*,T...) {} }
namespace fextl { template<class T> using vector=std::vector<T>; }
namespace FEXCore {
inline unsigned ilog2(size_t value) { assert(std::has_single_bit(value)); return std::countr_zero(value); }
namespace SHMStats { template<class T> struct AccumulationBlock { explicit AccumulationBlock(T*) {} }; }
namespace Allocator {
static unsigned clears;
inline void VirtualDontNeed(void* p,size_t n,bool) { assert(p && n <= 2*1024*1024); memset(p,0,n); ++clears; }
}
namespace Core {
struct Stats { uint64_t AccumulatedCacheReadLockTime{}, AccumulatedCacheWriteLockTime{}; };
struct Frame { struct { uint64_t L1Mask{}; } State; };
struct InternalThreadState { Stats* ThreadStats{}; Frame* CurrentFrame{}; };
}
namespace CPU { struct CodeBuffer {}; @NULL_GUARD@ }
struct LookupCacheBaseLockToken {};
struct LookupCacheWriteLockToken : LookupCacheBaseLockToken {};
struct GuestToHostMap {
  struct BlockEntry { uintptr_t HostCode; std::vector<uint64_t> CodePages; };
  std::map<uint64_t,BlockEntry> blocks;
  unsigned reads{};
  auto AcquireReadLock() { return LookupCacheBaseLockToken{}; }
  auto AcquireWriteLock() { return LookupCacheWriteLockToken{}; }
  BlockEntry* FindBlock(uint64_t a, const LookupCacheBaseLockToken&) {
    ++reads; auto it = blocks.find(a); return it == blocks.end() ? nullptr : &it->second;
  }
  const BlockEntry& AddBlockMapping(uint64_t a, std::span<const uint64_t> pages, void* code, const LookupCacheWriteLockToken&) {
    return blocks.insert_or_assign(a, BlockEntry{(uintptr_t)code, std::vector<uint64_t>(pages.begin(), pages.end())}).first->second;
  }
  void ClearCache(const LookupCacheWriteLockToken&) { blocks.clear(); }
};
struct CacheFixture {
  using LookupCache = CacheFixture;
  struct LookupCacheEntry { uintptr_t HostCode, GuestCode; };
  static constexpr size_t L1_WAYS = 2;
  static constexpr size_t L1_SET_BYTES = L1_WAYS * sizeof(LookupCacheEntry);
  static constexpr size_t MIN_L1_ENTRIES = 8192, MAX_L1_ENTRIES = 131072;
  std::vector<LookupCacheEntry> storage = std::vector<LookupCacheEntry>(MAX_L1_ENTRIES);
  uintptr_t L1Pointer = (uintptr_t)storage.data(), L1PointerMask = MIN_L1_ENTRIES - 1;
  uintptr_t AllocationBase = L1Pointer; size_t AllocationSize = MAX_L1_ENTRIES * sizeof(LookupCacheEntry);
  uintptr_t PagePointer{}, PageMemory{}, VirtualMemSize = 0x100000000ull;
  size_t CurrentL1Entries = MIN_L1_ENTRIES;
  uint64_t L2L3CacheHits{};
  std::chrono::time_point<std::chrono::system_clock> LastPeriod{};
  static constexpr std::chrono::seconds SamplePeriod{1};
  bool RecommitOnClear = false;
  bool dynamic = true, l2 = false; double increase = 1e30, decrease = 0;
  bool DynamicL1Cache() const { return dynamic; }
  bool DisableL2Cache() const { return !l2; }
  double DynamicL1CacheIncreaseCountHeuristic() const { return increase; }
  double DynamicL1CacheDecreaseCountHeuristic() const { return decrease; }
  std::map<uint64_t,std::set<uint64_t>> CachedCodePages;
  GuestToHostMap own; GuestToHostMap* Shared = &own;
  uintptr_t AllocateBackingForPage() { abort(); }
  void ClearL2Cache(const LookupCacheBaseLockToken&) { abort(); }
  @METHODS@
};
}
using namespace FEXCore;
static uint64_t random64(uint64_t& n) { n^=n<<13; n^=n>>7; n^=n<<17; return n; }
int main() {
  CacheFixture c; Core::Frame frame; Core::InternalThreadState thread{nullptr,&frame};
  LookupCacheWriteLockToken lock;
  const auto add=[&](CacheFixture& cache,uint64_t a,uint64_t code) {
    const uint64_t page = a & ~0xfffull;
    cache.AddBlockMapping(&thread, a, std::span{&page, 1}, (void*)code);
  };
  const auto find=[&](CacheFixture& cache,uint64_t a){return cache.FindBlock(&thread,a);};

  // 2-way conflict avoidance: two hot RIPs mapping to the same set stay resident with 0 L3 hits.
  const uint64_t a = 0x6a001234, b = a + 0x20000, wide = a + 0x7200000000ull;
  add(c, a, 0x120001000); add(c, b, 0x120002000);
  const unsigned before_pair = c.own.reads;
  for (unsigned pass = 0; pass < 100; ++pass) {
    assert(find(c, a) == 0x120001000);
    assert(find(c, b) == 0x120002000);
  }
  assert(c.own.reads == before_pair);
  // Make the stale way observable even when a later insertion would evict it.
  c.own.blocks.erase(a);
  c.InvalidateCache(a, lock);
  assert(!find(c, a) && find(c, b) == 0x120002000);
  add(c, a, 0x120001000);
  add(c, wide, 0x120003000);
  assert(find(c, wide) == 0x120003000 && !find(c, wide + 0x100000000ull));

  // SMC / page invalidation clears all ways and allows fresh re-insertion.
  c.own.blocks.erase(a); assert(c.InvalidateCacheRange(a & ~0xfffull, 4096));
  assert(!find(c, a)); add(c, a, 0x140007000); assert(find(c, a) == 0x140007000);

  // Dynamic growth: entry inserted at 8K sets must be invalidated after growing to 16K sets.
  CacheFixture grow; uint64_t guest = 0x6a010000;
  while ((guest & 4095) == (guest & 8191)) ++guest;
  add(grow, guest, 0x150001000);
  grow.LastPeriod = std::chrono::system_clock::now() - std::chrono::seconds(2);
  grow.increase = 1; grow.L2L3CacheHits = 255; grow.UpdateDynamicL1Stats(&thread,guest,0x150001000);
  assert(grow.CurrentL1Entries == 16384 && frame.State.L1Mask == (8191u << 5));
  grow.InvalidateCache(guest, lock); grow.own.blocks.erase(guest);
  assert(!find(grow, guest));

  // Shrink and regrow must not resurrect invalidated entries.
  add(grow, guest, 0x150002000); grow.increase = 1e30; grow.decrease = 1e6;
  grow.LastPeriod = std::chrono::system_clock::now() - std::chrono::seconds(2);
  grow.L2L3CacheHits = 255; grow.UpdateDynamicL1Stats(&thread,guest,0x150001000);
  assert(grow.CurrentL1Entries == 8192);
  grow.InvalidateCache(guest, lock); grow.own.blocks.erase(guest);
  grow.increase = 1; grow.LastPeriod = std::chrono::system_clock::now() - std::chrono::seconds(2);
  grow.L2L3CacheHits = 255; grow.UpdateDynamicL1Stats(&thread,guest,0x150001000);
  assert(!find(grow, guest));

  // Generation switch and ClearCache.
  GuestToHostMap newer; CPU::CodeBuffer previous;
  add(c, a, 0x160001000); c.ChangeGuestToHostMapping(previous, newer, lock);
  assert(c.CachedCodePages.empty() && !find(c, a));
  add(c, a, 0x170001000); assert(find(c, a) == 0x170001000);
  c.ClearCache(lock); assert(!find(c, a) && newer.blocks.empty());

  // Random stress across all dynamic masks.
  CacheFixture randomCache; uint64_t rng = 0x123456789abcdef;
  for (unsigned bits = 13; bits <= 17; bits++) {
    randomCache.ClearCache(lock); randomCache.L1PointerMask = (1ull << bits) - 1;
    for (unsigned i = 0; i < 20000; i++) {
      auto g = random64(rng) | 0x10000; auto h = 0x120000000ull + i * 16;
      add(randomCache, g, h); assert(find(randomCache, g) == h);
      if (i % 31 == 0) { randomCache.own.blocks.erase(g); randomCache.InvalidateCache(g, lock); assert(!find(randomCache, g)); }
    }
  }
  assert(Allocator::clears > 0);
  puts("PASS applied 2-way L1 C++ cache methods: 2-way conflict avoidance, SMC invalidation, resize, generation reset, random stress");
}
'''

fex_repo = find_submodule('FEX')
all_patches = sorted(patches.glob('*.patch'))
assert len(all_patches) >= 55, f'Expected >= 55 FEX patches, got {len(all_patches)}'

with tempfile.TemporaryDirectory(prefix='mdeck-l1-') as tmp:
    work = Path(tmp)
    fex_work = work / 'FEX'
    fex_work.mkdir()
    subprocess.run(['git', 'init', '-q', str(fex_work)], check=True)
    names = set(patch_touched_existing_files(all_patches))
    names.update([
        'FEXCore/Source/Interface/Core/LookupCache.h',
        'FEXCore/Source/Interface/Core/LookupCache.cpp',
        'FEXCore/Source/Interface/Core/Dispatcher/Dispatcher.cpp',
        'FEXCore/Source/Interface/Core/JIT/BranchOps.cpp',
    ])
    for name in sorted(names):
        out = fex_work / name
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(subprocess.check_output(['git', '-C', str(fex_repo), 'show', 'HEAD:' + name]))

    patch_copy = work / 'build/fex-patches'
    shutil.copytree(patches, patch_copy)
    subprocess.run(['bash', str(patch_copy / 'apply.sh')], check=True)
    subprocess.run(['bash', str(patch_copy / 'apply.sh'), '--check'], check=True)

    h = (fex_work / 'FEXCore/Source/Interface/Core/LookupCache.h').read_text()
    cpp = (fex_work / 'FEXCore/Source/Interface/Core/LookupCache.cpp').read_text()
    dispatcher = (fex_work / 'FEXCore/Source/Interface/Core/Dispatcher/Dispatcher.cpp').read_text()
    branch = (fex_work / 'FEXCore/Source/Interface/Core/JIT/BranchOps.cpp').read_text()

    assert 'constexpr static size_t L1_WAYS = 2;' in h
    assert 'constexpr static size_t L1_SET_BYTES = L1_WAYS * sizeof(LookupCacheEntry);' in h
    assert 'for (size_t Way = 0; Way < L1_WAYS; ++Way)' in h
    assert 'const size_t SetMask = (Entries / L1_WAYS) - 1;' in h
    assert dispatcher.count('FEXCore::ilog2(LookupCache::L1_SET_BYTES)') == 4
    assert dispatcher.count('for (size_t Way = 0; Way < LookupCache::L1_WAYS; ++Way)') == 3
    assert 'FEXCore::ilog2(LookupCache::L1_SET_BYTES)' in branch
    assert 'for (size_t Way = 0; Way < LookupCache::L1_WAYS; ++Way)' in branch
    print(f'PASS integration: all {len(all_patches)} FEX patches apply + verify; 2-way L1_WAYS=2 in LookupCache and all 4 emitted ARM64 probe sites')

    cxx = shutil.which('clang++') or shutil.which('c++') or shutil.which('g++')
    if cxx and has_cxx_stdlib(cxx, work):
        selected = [method(h, s) for s in [
            '  uintptr_t FindBlock(', '  void UpdateDynamicL1Stats(',
            '  void AddBlockMapping(', '  void InvalidateCache(', '  bool InvalidateCacheRange(',
            '  void ChangeGuestToHostMapping(', '  uintptr_t GetScaledL1PointerMask(',
            '  uint64_t L1SetMask(', '  LookupCacheEntry* GetL1Set(', '  void InsertL1(',
            '  void CacheBlockMapping(']]
        selected += [method(cpp, s).replace('LookupCache::', '') for s in
                     ['void LookupCache::ClearThreadLocalCaches(', 'void LookupCache::ClearCache(']]
        source = work / 'lookup.cpp'
        arm = (fex_work / 'FEXCore/Source/Interface/Core/ArchHelpers/Arm64Emitter.cpp').read_text()
        guard = method(arm, 'bool IosL1NullGuardEnabled() {')
        source.write_text(fixture.replace('@NULL_GUARD@', guard).replace('@METHODS@', '\n'.join(selected)))
        flags = [cxx, '-std=c++20', '-O1', '-g', '-Wall', '-Wextra', '-Werror', '-Wno-unused-parameter',
                 '-fsanitize=address,undefined', '-fno-sanitize-recover=all']
        for mode in ['wow64', 'arm64ec']:
            binary = work / mode
            subprocess.run(flags + (['-DARCHITECTURE_arm64ec'] if mode == 'arm64ec' else []) + [str(source), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True, timeout=30)
        # Negative control: invalidating only way 0 must fail under 2-way L1.
        broken = source.read_text().replace('for (size_t Way = 0; Way < L1_WAYS; ++Way) {\n        if (L1Set[Way].GuestCode == Address)',
                                            'for (size_t Way = 0; Way < 1; ++Way) {\n        if (L1Set[Way].GuestCode == Address)')
        assert broken != source.read_text(), 'single-way negative control must be applied'
        bad = work / 'bad.cpp'
        bad.write_text(broken)
        subprocess.run(flags + [str(bad), '-o', str(work / 'bad')], check=True)
        res = subprocess.run([str(work / 'bad')], capture_output=True, text=True, timeout=30)
        assert res.returncode != 0, 'negative control failed to detect single-way invalidation'
        print('PASS negative control: single-way invalidation bug detected')
    else:
        print('SKIP: host C++ standard library unavailable; skipped C++ 2-way LookupCache fixture execution')

    subprocess.run(['bash', str(patch_copy / 'apply.sh'), '--revert'], check=True)

bridge = (root / 'app/Madeira/WineProcessBridge.m').read_text()
assert bridge.index('unsetenv("MADEIRA_FEX_L1_HASH")') < bridge.index('export_config_variable(k, v)')
ui = (root / 'app/Madeira/Library.swift').read_text()
toggle = ui[ui.index('Toggle("Code cache lookup optimization (experimental)"'):ui.index('.accessibilityIdentifier("steam-cache-lookup-optimization")')]
update = toggle.index('let text = SteamCacheLookupSettings.text(previous, enabled: enabled)')
assert toggle.index('let previous = file.text') < update < toggle.index('guard file.write(text, replacing: previous)')
assert '.disabled(model.current != nil || model.startingScreen)' in toggle
print('PASS session/UI: clear stale env before profile export, persist selection, disable runtime edits')
