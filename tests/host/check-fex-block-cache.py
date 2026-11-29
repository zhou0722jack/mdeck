#!/usr/bin/env python3
"""Host checks for the persistent per-module FEX JIT block cache (0015).

Verifies:
1. C++20 behavior of build/fex-patches/PersistentBlockCache.h against xxhash:
   - .mbc serialize / parse round-trip and record alignment
   - corruption & version/fileId/configHash mismatch rejection
   - ASLR-normalized guest byte hashing (Rel32 / Rel64 invariant, SMC change detected)
   - ValidateAndPackBlock bounds & relocation safety (rejects NamedThunkMove, OOB, etc.)
   - ModuleCacheStore load, lookup, staging, milestone flush, and two-process merge union
2. FEX patch stack 0001..0015 + helper headers apply cleanly onto FEX HEAD in an isolated sandbox.
3. Shipped xtajit64.dll and xtajit.dll are valid ARM64/ARM64EC PE32+ DLLs with no kernel32.dll import.
4. App wiring: WineProcessBridge.m (env reset, cache dir creation, 512 MiB LRU prune),
   MadeiraConfig.swift (FEXBlockCacheSettings + FEXBlockCacheStorage compiled & exercised),
   Library.swift (Steam Advanced Performance toggle & clear button), and Localizable.xcstrings.
"""

from pathlib import Path
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
failures = []


def check(cond: bool, label: str) -> None:
    print(("PASS: " if cond else "FAIL: ") + label)
    if not cond:
        failures.append(label)


def parse_pe_imports_and_machine(path: Path):
    data = path.read_bytes()
    if len(data) < 0x100 or data[:2] != b"MZ":
        return None, []
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_off + 24 > len(data) or data[pe_off : pe_off + 4] != b"PE\0\0":
        return None, []
    machine, num_sections, _, _, _, opt_size, _ = struct.unpack_from("<HHIIIHH", data, pe_off + 4)
    opt_off = pe_off + 24
    magic = struct.unpack_from("<H", data, opt_off)[0]
    if magic != 0x20B:  # PE32+
        return machine, []
    import_rva, import_size = struct.unpack_from("<II", data, opt_off + 120)
    sections = []
    sec_off = opt_off + opt_size
    for i in range(num_sections):
        s_off = sec_off + i * 40
        _, v_size, v_addr, raw_size, raw_ptr = struct.unpack_from("<8sIIII", data, s_off)
        sections.append((v_addr, max(v_size, raw_size), raw_ptr))

    def rva_to_off(rva: int):
        for va, span, raw in sections:
            if va <= rva < va + span:
                off = raw + (rva - va)
                if off < len(data):
                    return off
        return None

    dlls = []
    if import_rva and import_size:
        off = rva_to_off(import_rva)
        while off is not None and off + 20 <= len(data):
            ilookup, _, _, name_rva, first_thunk = struct.unpack_from("<IIIII", data, off)
            if ilookup == 0 and name_rva == 0 and first_thunk == 0:
                break
            noff = rva_to_off(name_rva)
            if noff is not None:
                end = data.index(b"\0", noff)
                dlls.append(data[noff:end].decode("ascii", errors="replace").lower())
            off += 20
    return machine, dlls


def run_cpp_unit_tests() -> None:
    cpp_src = r"""
#include <cassert>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>
#include <FEXCore/Utils/PersistentBlockCache.h>

namespace fs = std::filesystem;
using namespace FEXCore::PersistentBlockCache;

namespace {
std::vector<uint8_t> MakeSyntheticCode(uint32_t CodeSize, uint32_t RelocOffLit, uint32_t RelocOffMov) {
  std::vector<uint8_t> Bytes(CodeSize, 0x1F);
  for (uint32_t i = 0; i + 4 <= CodeSize; i += 4) {
    Bytes[i + 0] = 0x1F;
    Bytes[i + 1] = 0x20;
    Bytes[i + 2] = 0x03;
    Bytes[i + 3] = 0xD5;
  }
  if (RelocOffLit + 8 <= CodeSize) {
    std::memset(Bytes.data() + RelocOffLit, 0xAA, 8);
  }
  if (RelocOffMov + 16 <= CodeSize) {
    std::memset(Bytes.data() + RelocOffMov, 0xBB, 16);
  }
  return Bytes;
}

std::string gTestDir;
bool PosixRead(std::string_view Path, std::vector<uint8_t>& Out) {
  Out.clear();
  std::ifstream In{std::string(Path), std::ios::binary | std::ios::ate};
  if (!In) return false;
  auto Sz = In.tellg();
  if (Sz <= 0 || static_cast<uint64_t>(Sz) > kMaxModuleFileBytes) return false;
  Out.resize(static_cast<size_t>(Sz));
  In.seekg(0);
  return static_cast<bool>(In.read(reinterpret_cast<char*>(Out.data()), Sz));
}
bool PosixAtomicWrite(std::string_view Dir, std::string_view Name, std::span<const uint8_t> Data) {
  fs::create_directories(fs::path(Dir));
  fs::path Dest = fs::path(Dir) / std::string(Name);
  fs::path Tmp = fs::path(Dir) / (std::string(Name) + ".tmp");
  {
    std::ofstream Out{Tmp, std::ios::binary | std::ios::trunc};
    if (!Out) return false;
    Out.write(reinterpret_cast<const char*>(Data.data()), static_cast<std::streamsize>(Data.size()));
    if (!Out) return false;
  }
  fs::rename(Tmp, Dest);
  return true;
}
std::string PosixDir() { return gTestDir; }
uint64_t PosixTime() {
  static uint64_t T = 1000000000ULL;
  T += 5000000000ULL;
  return T;
}
} // namespace

int main(int argc, char** argv) {
  assert(argc == 2);
  gTestDir = argv[1];

  // 1. ASLR normalization hash test (Rel32 + Rel64)
  std::unordered_map<uint32_t, uint32_t> Relocs;
  Relocs[0x104] = 0; // Rel32
  Relocs[0x110] = 1; // Rel64

  const uint64_t BaseA = 0x180000000ULL;
  const uint64_t BaseB = 0x7FF912340000ULL;
  std::vector<uint8_t> GuestA(32, 0x90);
  std::vector<uint8_t> GuestB(32, 0x90);

  uint32_t Ptr32A = static_cast<uint32_t>(BaseA + 0x2000);
  uint32_t Ptr32B = static_cast<uint32_t>(BaseB + 0x2000);
  uint64_t Ptr64A = BaseA + 0x4560;
  uint64_t Ptr64B = BaseB + 0x4560;
  std::memcpy(GuestA.data() + 4, &Ptr32A, 4);
  std::memcpy(GuestB.data() + 4, &Ptr32B, 4);
  std::memcpy(GuestA.data() + 16, &Ptr64A, 8);
  std::memcpy(GuestB.data() + 16, &Ptr64B, 8);

  const uint64_t HashA = ComputeNormalizedGuestHash(GuestA.data(), 0x100, 32, BaseA, &Relocs);
  const uint64_t HashB = ComputeNormalizedGuestHash(GuestB.data(), 0x100, 32, BaseB, &Relocs);
  assert(HashA != 0);
  assert(HashA == HashB);

  // SMC modification invalidates hash
  GuestB[2] = 0xCC;
  const uint64_t HashSmc = ComputeNormalizedGuestHash(GuestB.data(), 0x100, 32, BaseB, &Relocs);
  assert(HashSmc != HashA);

  // 2. ValidateAndPackBlock acceptance & rejections
  auto Code = MakeSyntheticCode(128, 80, 96);
  std::vector<RawEntryPoint> Eps = {{BaseA + 0x1000, 16}, {BaseA + 0x1010, 48}};
  std::vector<uint64_t> Pages = {BaseA + 0x1000};
  std::vector<RawRelocationInput> Rels = {
    {64, 0, 0, 0},       // NamedSymbolLiteral
    {80, 2, 0, 0x1200},  // GuestRIPLiteral (RVA)
    {96, 3, 5, 0x1300},  // GuestRIPMove (RVA)
  };
  StagedBlock Sb1;
  assert(ValidateAndPackBlock(BaseA + 0x1000, BaseA + 0x1000, 24, BaseA, BaseA + 0x10000, true,
                              HashA, 128, 64, 0, Code, Eps, Pages, Rels, Sb1));
  assert(Sb1.Header.BlockFlags == kBlockFlagMonoHacks);

  // Reject RELOC_NAMED_THUNK_MOVE (1)
  auto BadRels = Rels;
  BadRels.push_back({112, 1, 2, 0});
  StagedBlock BadSb;
  assert(!ValidateAndPackBlock(BaseA + 0x1000, BaseA + 0x1000, 24, BaseA, BaseA + 0x10000, false,
                               HashA, 128, 64, 0, Code, Eps, Pages, BadRels, BadSb));

  // Reject missing primary entry point
  std::vector<RawEntryPoint> MissingPrimary = {{BaseA + 0x1010, 48}};
  assert(!ValidateAndPackBlock(BaseA + 0x1000, BaseA + 0x1000, 24, BaseA, BaseA + 0x10000, false,
                               HashA, 128, 64, 0, Code, MissingPrimary, Pages, Rels, BadSb));

  // Reject out-of-module RVA
  auto OobRels = Rels;
  OobRels[1].GuestRIPOrRVA = 0x20000;
  assert(!ValidateAndPackBlock(BaseA + 0x1000, BaseA + 0x1000, 24, BaseA, BaseA + 0x10000, false,
                               HashA, 128, 64, 0, Code, Eps, Pages, OobRels, BadSb));

  // 3. Serialize / Parse round-trip + corruption checks (including odd NumCodePages padding)
  StagedBlock Sb2;
  std::vector<RawEntryPoint> Eps2 = {{BaseA + 0x2000, 16}};
  std::vector<uint64_t> Pages2 = {BaseA + 0x2000, BaseA + 0x3000};
  auto Code2 = MakeSyntheticCode(97, 64, 80); // unaligned 97-byte code payload tests 8-byte record padding
  assert(ValidateAndPackBlock(BaseA + 0x2000, BaseA + 0x2000, 18, BaseA, BaseA + 0x10000, false,
                              HashA ^ 0x1234, 97, 50, 0, Code2, Eps2, Pages2, {}, Sb2));

  ConfigFingerprint Fp {};
  Fp.HostType = 3;
  Fp.MaxInstPerBlock = 500;
  const uint64_t CfgHash = ComputeConfigHash(Fp);
  const uint64_t FileId = 0xCAFEBABE12345678ULL;

  std::vector<StagedBlock> Batch = {Sb1, Sb2};
  std::vector<uint8_t> Serialized;
  assert(SerializeModuleFile(FileId, CfgHash, nullptr, nullptr, Batch, Serialized));

  LoadedModuleFile Parsed;
  assert(ParseModuleFile(std::vector<uint8_t>(Serialized), FileId, CfgHash, Parsed));
  assert(Parsed.Blocks.size() == 2);
  assert(Parsed.Blocks.at(0x1000).EntryPoints.size() == 2);
  assert(Parsed.Blocks.at(0x2000).CodePageRVAs.size() == 2);

  // Corruption rejections
  assert(!ParseModuleFile(std::vector<uint8_t>(Serialized), FileId + 1, CfgHash, Parsed));
  assert(!ParseModuleFile(std::vector<uint8_t>(Serialized), FileId, CfgHash ^ 1, Parsed));
  auto BadCrc = Serialized;
  BadCrc.back() ^= 0xFF;
  assert(!ParseModuleFile(std::move(BadCrc), FileId, CfgHash, Parsed));
  auto Trunc = Serialized;
  Trunc.resize(Trunc.size() - 4);
  assert(!ParseModuleFile(std::move(Trunc), FileId, CfgHash, Parsed));

  // 4. ModuleCacheStore + multi-process union merge
  PlatformIOHooks Hooks {&PosixRead, &PosixAtomicWrite, &PosixDir, &PosixTime, nullptr};
  auto& Store = ModuleCacheStore::Instance();
  Store.RegisterPlatformIO(Hooks);

  // Seed disk file with Sb1 via external writer (simulating Process A having flushed first)
  std::vector<StagedBlock> ProcA = {Sb1};
  std::vector<uint8_t> DiskA;
  assert(SerializeModuleFile(FileId, CfgHash, nullptr, nullptr, ProcA, DiskA));
  const std::string Name = ModuleCacheStore::BuildCacheFileName("SteamClient64.dll", FileId, CfgHash);
  assert(Name.rfind("steamclient64.dll-", 0) == 0);
  assert(PosixAtomicWrite(gTestDir, Name, DiskA));

  // Process B loads, hits 0x1000, misses 0x2000, stages Sb2, and flushes — disk retains BOTH Sb1 & Sb2
  Store.LoadModuleCache(FileId, "SteamClient64.dll", CfgHash);
  auto L1 = Store.Lookup(FileId, CfgHash, 0x1000);
  assert(L1.Block != nullptr);
  assert(Store.Lookup(FileId, CfgHash, 0x2000).Block == nullptr);

  // Simulate Process A concurrently writing an additional Sb3 to disk before Process B flushes
  StagedBlock Sb3;
  std::vector<RawEntryPoint> Eps3 = {{BaseA + 0x4000, 16}};
  std::vector<uint64_t> Pages3 = {BaseA + 0x4000};
  assert(ValidateAndPackBlock(BaseA + 0x4000, BaseA + 0x4000, 12, BaseA, BaseA + 0x10000, false,
                              HashA ^ 0x5555, 97, 50, 0, Code2, Eps3, Pages3, {}, Sb3));
  std::vector<StagedBlock> ProcA2 = {Sb1, Sb3};
  std::vector<uint8_t> DiskA2;
  assert(SerializeModuleFile(FileId, CfgHash, nullptr, nullptr, ProcA2, DiskA2));
  assert(PosixAtomicWrite(gTestDir, Name, DiskA2));

  Store.StageBlock(FileId, CfgHash, std::move(Sb2));
  Store.FlushModule(FileId, CfgHash);

  auto L2 = Store.Lookup(FileId, CfgHash, 0x2000);
  auto L3 = Store.Lookup(FileId, CfgHash, 0x4000);
  assert(L2.Block != nullptr);
  assert(L3.Block != nullptr);

  return 0;
}
"""
    with tempfile.TemporaryDirectory(prefix="mdeck-bcache-test-") as tmp:
        w = Path(tmp)
        src = w / "test_bcache.cpp"
        bin_path = w / "test_bcache"
        cache_dir = w / "cache"
        src.write_text(cpp_src, encoding="utf-8")
        xxh = root / "FEX/External/xxhash/xxhash.c"
        xxh_inc = root / "FEX/External/xxhash"
        inc_dir = w / "inc"
        (inc_dir / "FEXCore/Utils").mkdir(parents=True)
        shutil.copy2(root / "build/fex-patches/PersistentBlockCache.h", inc_dir / "FEXCore/Utils/PersistentBlockCache.h")

        cxx = shutil.which("clang++") or shutil.which("c++")
        cc = shutil.which("clang") or shutil.which("cc")
        if cxx and cc and xxh.exists():
            subprocess.run([cc, "-O2", "-c", str(xxh), "-o", str(w / "xxhash.o")], check=True)
            subprocess.run([
                cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fsanitize=undefined",
                f"-I{inc_dir}", f"-I{xxh_inc}",
                str(src), str(w / "xxhash.o"), "-o", str(bin_path),
            ], check=True)
            res = subprocess.run([str(bin_path), str(cache_dir)], capture_output=True, text=True)
            check(res.returncode == 0, "PersistentBlockCache.h C++20/UBSan unit tests (round-trip, ASLR, SMC, merge)")
        else:
            check(False, "host C++ compiler or xxhash.c available")


def run_patch_stack_check() -> None:
    patches = sorted((root / "build/fex-patches").glob("*.patch"))
    check(any(p.name == "0015-ios-persistent-block-cache.patch" for p in patches),
          "0015-ios-persistent-block-cache.patch exists")
    fex_dirty = subprocess.check_output(["git", "-C", str(root / "FEX"), "status", "--porcelain"], text=True).strip()
    check(fex_dirty == "", "FEX submodule working tree is clean")

    with tempfile.TemporaryDirectory(prefix="mdeck-patch-stack-") as tmp:
        src = Path(tmp) / "fex"
        src.mkdir()
        subprocess.run(["git", "init", "-q", str(src)], check=True)
        files = set(re.findall(r"^--- a/(.+)$", "".join(p.read_text() for p in patches), re.M))
        for rel in sorted(files):
            dst = src / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(subprocess.check_output(["git", "-C", str(root / "FEX"), "show", f"HEAD:{rel}"]))
        all_ok = True
        for p in patches:
            r = subprocess.run(["git", "-C", str(src), "apply", str(p)], capture_output=True, text=True)
            if r.returncode != 0:
                print(f"  patch failed {p.name}: {r.stderr.strip()}")
                all_ok = False
                break
        check(all_ok, f"complete FEX patch stack ({len(patches)} patches) applies cleanly onto FEX HEAD")


def run_dll_checks() -> None:
    for rel, label, expected_machines in [
        ("app/Madeira/arm64ec-windows/xtajit64.dll", "xtajit64.dll (ARM64EC)", {0xA641, 0xAA64, 0x8664}),
        ("app/Madeira/aarch64-windows/xtajit.dll", "xtajit.dll (WoW64)", {0xAA64}),
    ]:
        p = root / rel
        check(p.exists() and p.stat().st_size > 1024 * 1024, f"{label} exists and non-trivial")
        machine, imports = parse_pe_imports_and_machine(p)
        check(machine in expected_machines, f"{label} PE machine {hex(machine) if machine else 'nil'}")
        check("ntdll.dll" in imports, f"{label} imports ntdll.dll")
        check("kernel32.dll" not in imports, f"{label} has ZERO kernel32.dll imports ({imports})")


def run_app_checks() -> None:
    bridge = (root / "app/Madeira/WineProcessBridge.m").read_text(encoding="utf-8")
    check("prepare_fex_block_cache_dir" in bridge and "MADEIRA_FEX_CACHE_DIR" in bridge,
          "WineProcessBridge.m prepares FEXBlockCache and exports MADEIRA_FEX_CACHE_DIR")
    check('unsetenv("MADEIRA_FEX_BLOCK_CACHE")' in bridge and "512ULL * 1024ULL * 1024ULL" in bridge,
          "WineProcessBridge.m resets MADEIRA_FEX_BLOCK_CACHE per session and enforces 512 MiB cap")

    cfg_text = (root / "app/Madeira/MadeiraConfig.swift").read_text(encoding="utf-8")
    check("enum FEXBlockCacheSettings" in cfg_text and "enum FEXBlockCacheStorage" in cfg_text,
          "MadeiraConfig.swift defines FEXBlockCacheSettings and FEXBlockCacheStorage")

    lib = (root / "app/Madeira/Library.swift").read_text(encoding="utf-8")
    check('accessibilityIdentifier("steam-fex-block-cache")' in lib and
          'accessibilityIdentifier("steam-fex-block-cache-clear")' in lib,
          "Library.swift exposes Persistent JIT code cache toggle and Clear button")

    swiftc = os.environ.get("SWIFTC") or shutil.which("swiftc")
    if swiftc:
        harness = r"""
import Foundation
@main struct Check {
    static func main() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mdeck-bcache-swift-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        assert(FEXBlockCacheSettings.enabled(global: [:], profile: "") == true)
        let off = FEXBlockCacheSettings.text("", enabled: false)
        assert(FEXBlockCacheSettings.enabled(global: [:], profile: off) == false)
        let on = FEXBlockCacheSettings.text(off, enabled: true)
        assert(FEXBlockCacheSettings.enabled(global: [:], profile: on) == true)

        let dir = FEXBlockCacheStorage.directory(prefix: tmp)!
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try! Data(repeating: 7, count: 4096).write(to: dir.appendingPathComponent("a.mbc"))
        try! Data(repeating: 9, count: 512).write(to: dir.appendingPathComponent("b.tmp"))
        try! Data(repeating: 1, count: 100).write(to: dir.appendingPathComponent("keep.txt"))
        let s1 = FEXBlockCacheStorage.stats(prefix: tmp)
        assert(s1.files == 2 && s1.bytes == 4608)
        try! FEXBlockCacheStorage.clear(prefix: tmp)
        let s2 = FEXBlockCacheStorage.stats(prefix: tmp)
        assert(s2.files == 0 && s2.bytes == 0)
        assert(FileManager.default.fileExists(atPath: dir.appendingPathComponent("keep.txt").path))
    }
}
"""
        with tempfile.TemporaryDirectory(prefix="mdeck-swift-bcache-") as tmp:
            w = Path(tmp)
            h = w / "check.swift"
            b = w / "check"
            h.write_text(harness, encoding="utf-8")
            subprocess.run([swiftc, "-parse-as-library", str(root / "app/Madeira/MadeiraConfig.swift"), str(h), "-o", str(b)], check=True)
            res = subprocess.run([str(b)], capture_output=True, text=True)
            check(res.returncode == 0, "Swift execution of FEXBlockCacheSettings + FEXBlockCacheStorage")

    xcstrings = json.loads((root / "app/Madeira/Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
    langs = ["de", "es", "ko", "pt-BR", "ru", "zh-Hans"]
    new_keys = [
        "Persistent JIT code cache",
        "The persistent JIT code cache setting could not be saved.",
        "Save translated x86-to-ARM64 code blocks on disk across launches to speed up Steam and game startups. On by default; takes effect on the next Steam launch. Games following this profile inherit the choice.",
        "JIT code cache size",
        "Empty",
        "Clear JIT code cache",
        "The JIT code cache could not be cleared.",
    ]
    missing_loc = [
        (k, l) for k in new_keys for l in langs
        if not xcstrings.get(k, {}).get("localizations", {}).get(l, {}).get("stringUnit", {}).get("value")
    ]
    check(not missing_loc, f"Localizable.xcstrings has all 6 languages for all 7 new UI keys ({missing_loc})")


run_cpp_unit_tests()
run_patch_stack_check()
run_dll_checks()
run_app_checks()

print("FAIL" if failures else "PASS")
sys.exit(1 if failures else 0)
