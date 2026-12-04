#!/usr/bin/env python3
"""Host checks for the persistent per-module FEX JIT block cache (0015).

Verifies:
1. C++20 behavior of build/fex-patches/PersistentBlockCache.h against xxhash:
   - .mbc serialize / parse round-trip and record alignment
   - corruption & version/fileId/configHash mismatch rejection
   - ASLR-normalized guest byte hashing (Rel32 / Rel64 invariant, SMC change detected)
   - ValidateAndPackBlock bounds & relocation safety (rejects NamedThunkMove, OOB, etc.)
   - ModuleCacheStore load, lookup, staging, milestone flush, and two-process merge union
2. FEX patch stack 0001..0017 + helper headers apply cleanly onto FEX HEAD in an isolated sandbox.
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
#include <new>
#include <string>
#include <type_traits>
#include <vector>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <unistd.h>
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
int gIoDepth = 0;
int gIoEnters = 0;
int gIoExits = 0;
bool gExpectIoGuard = false;
int gFullReads = 0;
int gWrites = 0;
bool gFailWrite = false;
uint64_t gNow = 1000000000ULL;
uintptr_t TestBeginIO() {
  ++gIoDepth;
  ++gIoEnters;
  return 0x1234u;
}
void TestEndIO(uintptr_t Token) {
  assert(Token == 0x1234u);
  assert(gIoDepth > 0);
  --gIoDepth;
  ++gIoExits;
}
bool PosixRead(std::string_view Path, std::vector<uint8_t>& Out) {
  if (gExpectIoGuard) assert(gIoDepth == 1);
  ++gFullReads;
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
  if (gExpectIoGuard) assert(gIoDepth == 1);
  if (gFailWrite) return false;
  ++gWrites;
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
uint64_t PosixTime() { return gNow; }
bool PosixHeader(std::string_view Path, FileHeader& Header) {
  if (gExpectIoGuard) assert(gIoDepth == 1);
  std::ifstream In{std::string(Path), std::ios::binary};
  return static_cast<bool>(In.read(reinterpret_cast<char*>(&Header), sizeof(Header)));
}
uintptr_t PosixLock(std::string_view Dir, std::string_view Name) {
  if (gExpectIoGuard) assert(gIoDepth == 1);
  fs::create_directories(fs::path(Dir));
  const auto Path = fs::path(Dir) / (std::string(Name) + ".lock");
  int Fd = open(Path.c_str(), O_CREAT | O_RDWR, 0600);
  if (Fd < 0) return 0;
  if (flock(Fd, LOCK_EX | LOCK_NB)) { close(Fd); return 0; }
  return static_cast<uintptr_t>(Fd + 1);
}
void PosixUnlock(uintptr_t Token) {
  if (gExpectIoGuard) assert(gIoDepth == 1);
  close(static_cast<int>(Token - 1));
}
} // namespace

int main(int argc, char** argv) {
  assert(argc == 2);
  gTestDir = argv[1];
  static_assert(kFormatVersion == 3);

  // Rebind the exact Build 98 TSD instruction, preserving both registers.
  for (uint32_t Registers : {0x108u, 0x14Au}) {
    uint32_t Insn = 0xf9449c00u | Registers;
    auto* Bytes = reinterpret_cast<uint8_t*>(&Insn);
    assert(PatchArm64LdrUImm64Offset(Bytes, 4, 0, 0x930));
    assert(Insn == (0xf9449800u | Registers));
    if (Registers == 0x108u) assert(Insn == 0xf9449908u);
    for (uint32_t Bad : {0u, 1u, 0x931u, 0x8000u, 0xffffffffu}) {
      assert(!PatchArm64LdrUImm64Offset(Bytes, 4, 0, Bad));
      assert(Insn == (0xf9449800u | Registers));
    }
    assert(PatchArm64LdrUImm64Offset(Bytes, 4, 0, 0x7ff8));
    assert(!PatchArm64LdrUImm64Offset(nullptr, 4, 0, 0x930));
    for (uint32_t Off : {1u, 4u, 0xfffffffcu}) {
      assert(!PatchArm64LdrUImm64Offset(Bytes, 4, Off, 0x930));
    }
    assert(!PatchArm64LdrUImm64Offset(Bytes, 3, 0, 0x930));
  }
  for (uint32_t Insn : {0xd503201fu, 0xf9000108u, 0xb9449d08u, 0xf8400108u}) {
    const uint32_t Before = Insn;
    assert(!PatchArm64LdrUImm64Offset(reinterpret_cast<uint8_t*>(&Insn), 4, 0, 0x930));
    assert(Insn == Before);
  }

  // 1. ASLR normalization hash test (Rel32 + Rel64)
  std::vector<std::pair<uint32_t, uint32_t>> Relocs {{0x104, 0}, {0x110, 1}};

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

  std::vector<std::pair<uint32_t, uint32_t>> EmptyRelocs;
  assert(ComputeNormalizedGuestHash(GuestA.data(), 0x100, 32, BaseA, &EmptyRelocs) == XXH3_64bits(GuestA.data(), 32));
  assert(ComputeNormalizedGuestHash(GuestA.data(), 0x200, 32, BaseA, &Relocs) == XXH3_64bits(GuestA.data(), 32));
  assert(ComputeNormalizedGuestHash(GuestA.data(), 0, 32, BaseA, &Relocs) == XXH3_64bits(GuestA.data(), 32));

  // SMC modification invalidates hash
  GuestB[2] = 0xCC;
  const uint64_t HashSmc = ComputeNormalizedGuestHash(GuestB.data(), 0x100, 32, BaseB, &Relocs);
  assert(HashSmc != HashA);

  // 1b. Large-span (>4096 bytes) normalization fallback hash test
  std::vector<std::pair<uint32_t, uint32_t>> LargeRelocs {{0x1000 + 4100, 0}};
  std::vector<uint8_t> LargeA(5120, 0x90);
  std::vector<uint8_t> LargeB(5120, 0x90);
  uint32_t LargePtrA = static_cast<uint32_t>(BaseA + 0x9000);
  uint32_t LargePtrB = static_cast<uint32_t>(BaseB + 0x9000);
  std::memcpy(LargeA.data() + 4100, &LargePtrA, 4);
  std::memcpy(LargeB.data() + 4100, &LargePtrB, 4);
  const uint64_t LargeHashA = ComputeNormalizedGuestHash(LargeA.data(), 0x1000, 5120, BaseA, &LargeRelocs);
  const uint64_t LargeHashB = ComputeNormalizedGuestHash(LargeB.data(), 0x1000, 5120, BaseB, &LargeRelocs);
  assert(LargeHashA != 0 && LargeHashA == LargeHashB);
  LargeB[4500] ^= 0x11;
  assert(ComputeNormalizedGuestHash(LargeB.data(), 0x1000, 5120, BaseB, &LargeRelocs) != LargeHashA);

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
  assert((Sb1.Header.BlockFlags & kBlockFlagMonoHacks) != 0);

  // Both process-specific relocations survive serialization, with canonical metadata.
  for (uint8_t RawType : {uint8_t(4), uint8_t(5)}) {
    const uint32_t Width = RawType == 4 ? 4u : 16u;
    const auto Kind = RawType == 4 ? CompactRelocType::IosTebTsdLdrImm : CompactRelocType::GuestBaseMove;
    std::vector<RawRelocationInput> DynamicRels {{128u - Width, RawType, 17, 0xdeadbeef}};
    StagedBlock Dynamic;
    assert(ValidateAndPackBlock(BaseA + 0x1000, BaseA + 0x1000, 24, BaseA, BaseA + 0x10000, false,
                               HashA, 128, 64, 0, Code, Eps, Pages, DynamicRels, Dynamic));
    std::vector<StagedBlock> DynamicBatch {Dynamic};
    ByteVector Encoded;
    assert(SerializeModuleFile(123, 456, nullptr, nullptr, DynamicBatch, Encoded));
    LoadedModuleFile Decoded;
    assert(ParseModuleFile(std::move(Encoded), 123, 456, Decoded));
    const auto View = Decoded.ViewAt(Decoded.Blocks[0]);
    assert(View.Relocations.size() == 1);
    assert(View.Relocations[0].Type == static_cast<uint8_t>(Kind));
    assert(View.Relocations[0].RegIdx == 0 && View.Relocations[0].TargetRVA == 0);
    auto R = View.Relocations[0];
    for (uint32_t Off : {129u - Width, 132u - Width, 0xfffffffcu}) {
      R.Offset = Off;
      assert(!ValidateParsedBlockBounds(View.Header, View.EntryPoints, std::span(&R, 1)));
      DynamicRels[0].Offset = Off;
      assert(!ValidateAndPackBlock(BaseA + 0x1000, BaseA + 0x1000, 24, BaseA, BaseA + 0x10000, false,
                                  HashA, 128, 64, 0, Code, Eps, Pages, DynamicRels, Dynamic));
    }
    R = View.Relocations[0];
    R.RegIdx = 1;
    assert(!ValidateParsedBlockBounds(View.Header, View.EntryPoints, std::span(&R, 1)));
    R.RegIdx = 0;
    R.TargetRVA = 1;
    assert(!ValidateParsedBlockBounds(View.Header, View.EntryPoints, std::span(&R, 1)));
  }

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

  // 3. Serialize / Parse round-trip + compression + corruption checks
  assert((Sb1.Header.BlockFlags & kBlockFlagCodeCompressed) != 0);
  assert(Sb1.Header.StoredCodeSize > 0 && Sb1.Header.StoredCodeSize < Sb1.Header.CodeSize);
  StagedBlock Sb2;
  std::vector<RawEntryPoint> Eps2 = {{BaseA + 0x2000, 16}};
  std::vector<uint64_t> Pages2 = {BaseA + 0x2000, BaseA + 0x3000};
  auto Code2 = MakeSyntheticCode(97, 64, 80); // unaligned 97-byte code payload tests 8-byte record padding
  assert(ValidateAndPackBlock(BaseA + 0x2000, BaseA + 0x2000, 18, BaseA, BaseA + 0x10000, false,
                              HashA ^ 0x1234, 97, 50, 0, Code2, Eps2, Pages2, {}, Sb2));

  static_assert(sizeof(ConfigFingerprint) == 64);
  static_assert(std::has_unique_object_representations_v<ConfigFingerprint>);
  alignas(ConfigFingerprint) uint8_t RawStackA[sizeof(ConfigFingerprint)];
  alignas(ConfigFingerprint) uint8_t RawStackB[sizeof(ConfigFingerprint)];
  std::memset(RawStackA, 0xAA, sizeof(RawStackA));
  std::memset(RawStackB, 0x55, sizeof(RawStackB));
  auto* StackFpA = ::new (RawStackA) ConfigFingerprint {};
  auto* StackFpB = ::new (RawStackB) ConfigFingerprint {};
  StackFpA->HostType = 3;
  StackFpB->HostType = 3;
  StackFpA->MaxInstPerBlock = 500;
  StackFpB->MaxInstPerBlock = 500;
  assert(std::memcmp(StackFpA, StackFpB, sizeof(ConfigFingerprint)) == 0);
  assert(ComputeConfigHash(*StackFpA) == ComputeConfigHash(*StackFpB));

  ConfigFingerprint Fp {};
  Fp.HostType = 3;
  Fp.MaxInstPerBlock = 500;
  const uint64_t CfgHash = ComputeConfigHash(Fp);
  auto ScaleFp = Fp;
  ScaleFp.TSCScale = 1;
  const auto Scale1Hash = ComputeConfigHash(ScaleFp);
  ScaleFp.TSCScale = 2;
  assert(Scale1Hash != CfgHash && ComputeConfigHash(ScaleFp) != Scale1Hash && ComputeConfigHash(ScaleFp) != CfgHash);
  assert(CfgHash == ComputeConfigHash(*StackFpA));
  const uint64_t FileId = 0xCAFEBABE12345678ULL;

  std::vector<StagedBlock> Batch = {Sb1, Sb2};
  std::vector<uint8_t> Serialized;
  assert(SerializeModuleFile(FileId, CfgHash, nullptr, nullptr, Batch, Serialized));
  auto Version2 = Serialized;
  reinterpret_cast<FileHeader*>(Version2.data())->Version = 2;
  LoadedModuleFile OldVersion;
  assert(!ParseModuleFile(std::move(Version2), FileId, CfgHash, OldVersion));

  LoadedModuleFile Parsed;
  assert(ParseModuleFile(std::vector<uint8_t>(Serialized), FileId, CfgHash, Parsed));
  assert(Parsed.Blocks.size() == 2);
  auto V0 = Parsed.ViewAt(Parsed.Blocks.at(0));
  assert(V0.EntryPoints.size() == 2);
  assert((V0.Header.BlockFlags & kBlockFlagCodeCompressed) != 0);
  std::vector<uint8_t> RestoredCode(V0.Header.CodeSize);
  assert(Lz4DecompressBlock(V0.CodeBytes, RestoredCode) && RestoredCode == Code);
  assert(Parsed.ViewAt(Parsed.Blocks.at(1)).CodePageRVAs.size() == 2);

  assert(sizeof(LoadedModuleFile::BlockIndex) == 8);
  assert(Parsed.Blocks[0].GuestEntryRVA == 0x1000 && Parsed.Blocks[1].GuestEntryRVA == 0x2000);
  // An internally built index must exactly match the fully validated disk index.
  ByteVector IndexedBytes;
  LoadedModuleFile Indexed;
  assert(SerializeModuleFile(FileId, CfgHash, nullptr, nullptr, Batch, IndexedBytes, &Indexed.Blocks));
  Indexed.RawBytes = std::move(IndexedBytes);
  assert(Indexed.RawBytes == Serialized);
  for (size_t i = 0; i < Parsed.Blocks.size(); ++i) {
    assert(Parsed.Blocks[i].RecordOffset == Indexed.Blocks[i].RecordOffset);
    assert(Indexed.ViewAt(Indexed.Blocks[i]).Header.GuestEntryRVA == Parsed.Blocks[i].GuestEntryRVA);
  }
  // Valid checksums do not excuse duplicate or descending guest RVAs.
  for (uint32_t BadRVA : {0x1000u, 0x800u}) {
    auto BadOrder = Serialized;
    auto* H = reinterpret_cast<FileHeader*>(BadOrder.data());
    auto* B = reinterpret_cast<BlockRecordHeader*>(BadOrder.data() + Parsed.Blocks[1].RecordOffset);
    B->GuestEntryRVA = BadRVA;
    B->GuestMinRVA = BadRVA;
    auto* E = reinterpret_cast<BlockEntryOffset*>(B + 1);
    E->GuestRVA = BadRVA;
    H->PayloadCRC = XXH3_64bits(BadOrder.data() + sizeof(FileHeader), H->PayloadSize);
    LoadedModuleFile Reject;
    assert(!ParseModuleFile(std::move(BadOrder), FileId, CfgHash, Reject));
  }

  // Corruption rejections
  assert(!ParseModuleFile(std::vector<uint8_t>(Serialized), FileId + 1, CfgHash, Parsed));
  assert(!ParseModuleFile(std::vector<uint8_t>(Serialized), FileId, CfgHash ^ 1, Parsed));
  auto BadCrc = Serialized;
  BadCrc.back() ^= 0xFF;
  assert(!ParseModuleFile(std::move(BadCrc), FileId, CfgHash, Parsed));
  auto Trunc = Serialized;
  Trunc.resize(Trunc.size() - 4);
  assert(!ParseModuleFile(std::move(Trunc), FileId, CfgHash, Parsed));

  // 4. ModuleCacheStore + InternalIOGuard + multi-process union merge + saturation
  PlatformIOHooks Hooks {&PosixRead, &PosixAtomicWrite, &PosixDir, &PosixTime, nullptr, &PosixHeader, &PosixLock, &PosixUnlock};
  auto& Store = ModuleCacheStore::Instance();
  Store.SetInternalIOGuard(&TestBeginIO, &TestEndIO);
  Store.RegisterPlatformIO(Hooks);

  // Seed disk file with Sb1 via external writer (simulating Process A having flushed first)
  std::vector<StagedBlock> ProcA = {Sb1};
  std::vector<uint8_t> DiskA;
  assert(SerializeModuleFile(FileId, CfgHash, nullptr, nullptr, ProcA, DiskA));
  const std::string Name = ModuleCacheStore::BuildCacheFileName("SteamClient64.dll", FileId, CfgHash);
  assert(Name.rfind("steamclient64.dll-", 0) == 0);
  assert(PosixAtomicWrite(gTestDir, Name, DiskA));

  // Process B loads, hits 0x1000, misses 0x2000, stages Sb2, and flushes — disk retains BOTH Sb1 & Sb2
  gExpectIoGuard = true;
  const int EntersBefore = gIoEnters;
  Store.LoadModuleCache(FileId, "SteamClient64.dll", CfgHash);
  assert(gIoDepth == 0 && gIoEnters == EntersBefore + 1 && gIoExits == gIoEnters);
  auto L1 = Store.Lookup(FileId, CfgHash, 0x1000);
  assert(L1.Block.has_value());
  assert(Store.Lookup(FileId, CfgHash, 0x2000).Block == std::nullopt);

  // Simulate Process A concurrently writing an additional Sb3 to disk before Process B flushes
  StagedBlock Sb3;
  std::vector<RawEntryPoint> Eps3 = {{BaseA + 0x4000, 16}};
  std::vector<uint64_t> Pages3 = {BaseA + 0x4000};
  assert(ValidateAndPackBlock(BaseA + 0x4000, BaseA + 0x4000, 12, BaseA, BaseA + 0x10000, false,
                              HashA ^ 0x5555, 97, 50, 0, Code2, Eps3, Pages3, {}, Sb3));
  std::vector<StagedBlock> ProcA2 = {Sb1, Sb3};
  std::vector<uint8_t> DiskA2;
  assert(SerializeModuleFile(FileId, CfgHash, nullptr, nullptr, ProcA2, DiskA2));
  gExpectIoGuard = false;
  assert(PosixAtomicWrite(gTestDir, Name, DiskA2));
  gExpectIoGuard = true;

  Store.StageBlock(FileId, CfgHash, std::move(Sb2));
  Store.FlushModule(FileId, CfgHash);
  assert(gIoDepth == 0 && gIoEnters > EntersBefore + 3 && gIoExits == gIoEnters);

  auto L2 = Store.Lookup(FileId, CfgHash, 0x2000);
  auto L3 = Store.Lookup(FileId, CfgHash, 0x4000);
  assert(L2.Block.has_value());
  assert(L3.Block.has_value());

  // Unchanged header avoids a full reread; writer contention keeps staged data.
  const int ReadsBefore = gFullReads;
  Store.StageBlock(FileId, CfgHash, StagedBlock(Sb1));
  gExpectIoGuard = false;
  const uintptr_t Held = PosixLock(gTestDir, Name);
  gExpectIoGuard = true;
  assert(Held);
  const int WritesBefore = gWrites;
  Store.FlushModule(FileId, CfgHash);
  assert(Store.HasFlushDue() && gWrites == WritesBefore);
  gExpectIoGuard = false;
  PosixUnlock(Held);
  gExpectIoGuard = true;
  Store.FlushModule(FileId, CfgHash);
  assert(gFullReads == ReadsBefore && gWrites == WritesBefore + 1);
  Store.StageBlock(FileId, CfgHash, StagedBlock(Sb1));
  gFailWrite = true;
  Store.FlushModule(FileId, CfgHash);
  assert(Store.HasFlushDue() && gWrites == WritesBefore + 1);
  gFailWrite = false;
  Store.FlushModule(FileId, CfgHash);
  assert(gWrites == WritesBefore + 2);

  // Release registry ownership while a reader still owns the previous snapshot.
  L1 = Store.Lookup(FileId, CfgHash, 0x1000);
  std::weak_ptr<const LoadedModuleFile> Retained = L1.File;
  Store.ReleaseAll();
  assert(!Store.HasFlushDue() && !Store.Lookup(FileId, CfgHash, 0x1000).Block);
  assert(L1.Block->Header.GuestEntryRVA == 0x1000 && !Retained.expired());
  L1 = {};
  assert(Retained.expired());

  // Milestones and the 8-second quiet interval suppress startup writes.
  const uint64_t TimingId = FileId + 3;
  Store.LoadModuleCache(TimingId, "timing.dll", CfgHash);
  for (unsigned i = 0; i < 2047; ++i) Store.StageBlock(TimingId, CfgHash, StagedBlock(Sb1));
  assert(!Store.HasFlushDue());
  Store.StageBlock(TimingId, CfgHash, StagedBlock(Sb1));
  assert(Store.HasFlushDue());
  const int BeforeTiming = gWrites;
  Store.FlushDueModules();
  assert(gWrites == BeforeTiming);
  gNow += kFlushIntervalNs;
  Store.FlushDueModules();
  assert(gWrites == BeforeTiming + 1);
  for (unsigned i = 0; i < 4095; ++i) Store.StageBlock(TimingId, CfgHash, StagedBlock(Sb1));
  assert(!Store.HasFlushDue());
  Store.StageBlock(TimingId, CfgHash, StagedBlock(Sb1));
  Store.FlushDueModules();
  assert(gWrites == BeforeTiming + 1);
  gNow += kFlushIntervalNs;
  Store.FlushDueModules();
  assert(gWrites == BeforeTiming + 2);
  Store.ReleaseAll();

  // Two real OS processes contend for the same read/merge/rename transaction.
  const uint64_t ForkId = FileId + 4;
  int Ready[2], Go[2];
  assert(pipe(Ready) == 0 && pipe(Go) == 0);
  pid_t Children[2];
  for (int i = 0; i < 2; ++i) {
    Children[i] = fork();
    assert(Children[i] >= 0);
    if (Children[i] == 0) {
      Store.LoadModuleCache(ForkId, "fork.dll", CfgHash);
      Store.StageBlock(ForkId, CfgHash, StagedBlock(i ? Sb3 : Sb1));
      char Byte = 'x';
      assert(write(Ready[1], &Byte, 1) == 1);
      assert(read(Go[0], &Byte, 1) == 1);
      for (int Attempt = 0; Attempt < 100; ++Attempt) {
        Store.FlushModule(ForkId, CfgHash);
        if (Store.Lookup(ForkId, CfgHash, i ? 0x4000 : 0x1000).Block) _exit(0);
        usleep(1000);
      }
      _exit(2);
    }
  }
  char Byte;
  assert(read(Ready[0], &Byte, 1) == 1 && read(Ready[0], &Byte, 1) == 1);
  assert(write(Go[1], "xx", 2) == 2);
  for (auto Child : Children) {
    int Status;
    assert(waitpid(Child, &Status, 0) == Child && WIFEXITED(Status) && WEXITSTATUS(Status) == 0);
  }
  close(Ready[0]); close(Ready[1]); close(Go[0]); close(Go[1]);
  Store.LoadModuleCache(ForkId, "fork.dll", CfgHash);
  assert(Store.Lookup(ForkId, CfgHash, 0x1000).Block && Store.Lookup(ForkId, CfgHash, 0x4000).Block);
  Store.ReleaseAll();

  // 5. Saturation cap skips subsequent StageBlock / disk churn once >= kSaturatedModuleBytes
  // Use incompressible pseudo-random bytes so blocks exercise the raw fallback path at full size.
  const uint64_t SatFileId = 0xDEADBEEF12340001ULL;
  std::vector<uint8_t> BigCode(256u * 1024u);
  uint32_t Prng = 0x13579BDFu;
  for (size_t i = 0; i < BigCode.size(); ++i) {
    Prng ^= Prng << 13; Prng ^= Prng >> 17; Prng ^= Prng << 5;
    BigCode[i] = static_cast<uint8_t>(Prng >> 24);
  }
  std::vector<StagedBlock> SatBatch;
  const uint32_t NumBigBlocks = static_cast<uint32_t>((kSaturatedModuleBytes + 256u * 1024u - 1u) / (256u * 1024u)) + 1u;
  for (uint32_t idx = 0; idx < NumBigBlocks; ++idx) {
    StagedBlock BigSb;
    const uint64_t EntryVA = BaseA + 0x10000ULL + static_cast<uint64_t>(idx) * 0x100ULL;
    std::vector<RawEntryPoint> BigEps = {{EntryVA, 16}};
    std::vector<uint64_t> BigPages = {BaseA + 0x10000ULL};
    assert(ValidateAndPackBlock(EntryVA, BaseA + 0x10000ULL, 16, BaseA, BaseA + 0x200000ULL, false,
                                HashA ^ (idx + 1ULL), static_cast<uint32_t>(BigCode.size()), 64, 0,
                                BigCode, BigEps, BigPages, {}, BigSb));
    assert((BigSb.Header.BlockFlags & kBlockFlagCodeCompressed) == 0);
    assert(BigSb.Header.StoredCodeSize == BigCode.size());
    SatBatch.push_back(std::move(BigSb));
  }
  std::vector<uint8_t> SatDisk;
  assert(SerializeModuleFile(SatFileId, CfgHash, nullptr, nullptr, SatBatch, SatDisk));
  assert(SatDisk.size() >= kSaturatedModuleBytes);
  const std::string SatName = ModuleCacheStore::BuildCacheFileName("libcef.dll", SatFileId, CfgHash);
  gExpectIoGuard = false;
  assert(PosixAtomicWrite(gTestDir, SatName, SatDisk));
  gExpectIoGuard = true;
  Store.LoadModuleCache(SatFileId, "libcef.dll", CfgHash);
  assert(Store.Lookup(SatFileId, CfgHash, 0x10000).Block.has_value());
  const int IoBeforeSatStage = gIoEnters;
  StagedBlock ExtraSat;
  std::vector<RawEntryPoint> ExtraEps = {{BaseA + 0x90000ULL, 16}};
  std::vector<uint64_t> ExtraPages = {BaseA + 0x90000ULL};
  assert(ValidateAndPackBlock(BaseA + 0x90000ULL, BaseA + 0x90000ULL, 16, BaseA, BaseA + 0x200000ULL, false,
                              HashA ^ 0x9999, 97, 50, 0, Code2, ExtraEps, ExtraPages, {}, ExtraSat));
  Store.StageBlock(SatFileId, CfgHash, std::move(ExtraSat));
  Store.FlushModule(SatFileId, CfgHash);
  assert(gIoEnters == IoBeforeSatStage);
  assert(Store.Lookup(SatFileId, CfgHash, 0x90000).Block == std::nullopt);
  Store.ReleaseAll();

  // 6. LZ4 block compression edge cases + corrupt stream rejections
  {
    std::vector<uint8_t> LargeRep(4096, 0x7Au);
    for (size_t i = 0; i < 300; ++i) LargeRep[i] = static_cast<uint8_t>((i * 29u + 7u) & 0xFFu); // >=270 literals
    for (size_t i = 300; i < 900; ++i) LargeRep[i] = 0xAAu; // Offset=1 RLE > 270
    ByteVector Cmp;
    assert(Lz4CompressBlock(LargeRep, Cmp) && Cmp.size() < LargeRep.size());
    std::vector<uint8_t> Dec(LargeRep.size());
    assert(Lz4DecompressBlock(Cmp, Dec) && Dec == LargeRep);

    // Reject truncated, bad-offset, overrun, and trailing-byte streams
    auto BadTrunc = Cmp;
    BadTrunc.pop_back();
    assert(!Lz4DecompressBlock(BadTrunc, Dec));
    auto BadExtra = Cmp;
    BadExtra.push_back(0x00);
    assert(!Lz4DecompressBlock(BadExtra, Dec));
    std::vector<uint8_t> ZeroOff = {0x10, 0x41, 0x00, 0x00, 0x50, 1, 2, 3, 4, 5};
    std::vector<uint8_t> Out10(10);
    assert(!Lz4DecompressBlock(ZeroOff, Out10));
    std::vector<uint8_t> Tiny(32, 0x11);
    assert(!Lz4CompressBlock(Tiny, Cmp));
  }

  // 7. Steady-state medium-DLL flush (64 unique blocks, rate-limited kMaxSteadyFlushesPerTick) + lock-free stats
  {
    const std::array<uint64_t, 3> MedIds = {FileId + 100, FileId + 101, FileId + 102};
    const std::array<const char*, 3> MedNames = {"sdl3.dll", "tier0_s64.dll", "vstdlib_s64.dll"};
    for (size_t m = 0; m < 3; ++m) {
      Store.LoadModuleCache(MedIds[m], MedNames[m], CfgHash);
      for (uint32_t b = 0; b < kSteadyMinStagedBlocks; ++b) {
        StagedBlock MedSb;
        const uint64_t VA = BaseA + 0x1000ULL + static_cast<uint64_t>(b) * 0x40ULL;
        std::vector<RawEntryPoint> MedEps = {{VA, 16}};
        assert(ValidateAndPackBlock(VA, VA, 12, BaseA, BaseA + 0x20000ULL, false,
                                    HashA ^ (b + 1ULL) ^ (m << 16), 97, 50, 0, Code2, MedEps, Pages, {}, MedSb));
        Store.StageBlock(MedIds[m], CfgHash, std::move(MedSb));
      }
    }
    assert(!Store.HasFlushDue());
    assert(Store.ShouldCheckFlush());
    const int WritesStart = gWrites;
    Store.FlushDueModules(); // initializes sweep clock; 0 writes
    assert(gWrites == WritesStart);
    gNow += kSteadyFlushDelayNs - 1ULL;
    Store.FlushDueModules();
    assert(gWrites == WritesStart);
    gNow += 1ULL;
    Store.FlushDueModules(); // flushes 2 of 3 medium DLLs
    assert(gWrites == WritesStart + 2);
    Store.FlushDueModules(); // rate-limited by kSteadyRetrySpacingNs
    assert(gWrites == WritesStart + 2);
    gNow += kSteadyRetrySpacingNs;
    Store.FlushDueModules(); // flushes 3rd medium DLL
    assert(gWrites == WritesStart + 3);
    assert(!Store.ShouldCheckFlush());

    auto HitEntry = Store.Lookup(MedIds[0], CfgHash, 0x1000);
    assert(HitEntry.Entry != nullptr && HitEntry.Block.has_value());
    Store.RecordHit(HitEntry.Entry);
    Store.RecordHashReject(HitEntry.Entry);
    auto St = Store.GetStats();
    assert(St.Hits == 1 && St.HashRejects == 1 && St.Saved == 3u * kSteadyMinStagedBlocks);
    Store.ReleaseAll();
  }

  // 8. Adaptive per-module file limit (up to 64 MiB for large PEs) + urgent high-water flush
  {
    assert(ComputeModuleFileLimit(0) == 16u * 1024u * 1024u);
    assert(ComputeModuleFileLimit(10u * 1024u * 1024u) == 16u * 1024u * 1024u);
    assert(ComputeModuleFileLimit(90u * 1024u * 1024u) == 30u * 1024u * 1024u);
    assert(ComputeModuleFileLimit(210u * 1024u * 1024u) == 64u * 1024u * 1024u);

    const uint64_t CefId = FileId + 200;
    const uint64_t CefImageSize = 210u * 1024u * 1024u;
    gNow = 1000000000ULL;
    Store.LoadModuleCache(CefId, "libcef.dll", CfgHash, CefImageSize);

    std::vector<uint8_t> BigCode(256u * 1024u);
    uint32_t Prng = 0x2468ACE1u;
    for (size_t i = 0; i < BigCode.size(); ++i) {
      Prng ^= Prng << 13; Prng ^= Prng >> 17; Prng ^= Prng << 5;
      BigCode[i] = static_cast<uint8_t>(Prng >> 24);
    }

    // Stage 2 batches of 50 incompressible 256 KiB blocks (~12.5 MiB each, total ~25 MiB > 16 MiB default cap).
    // Each batch exceeds kUrgentStagedModuleBytes (12 MiB) and must flush after kUrgentFlushIntervalNs (1.5s < 8s).
    const int WritesBeforeUrgent = gWrites;
    for (uint32_t batch = 0; batch < 2u; ++batch) {
      for (uint32_t i = 0; i < 50u; ++i) {
        const uint32_t idx = batch * 50u + i;
        StagedBlock BigSb;
        const uint64_t EntryVA = BaseA + 0x10000ULL + static_cast<uint64_t>(idx) * 0x100ULL;
        std::vector<RawEntryPoint> BigEps = {{EntryVA, 16}};
        std::vector<uint64_t> BigPages = {BaseA + 0x10000ULL};
        assert(ValidateAndPackBlock(EntryVA, BaseA + 0x10000ULL, 16, BaseA, BaseA + 0x200000ULL, false,
                                    HashA ^ (idx + 0x1001ULL), static_cast<uint32_t>(BigCode.size()), 64, 0,
                                    BigCode, BigEps, BigPages, {}, BigSb));
        Store.StageBlock(CefId, CfgHash, std::move(BigSb));
      }
      assert(Store.HasFlushDue());
      gNow += kUrgentFlushIntervalNs - 1ULL;
      Store.FlushDueModules();
      assert(gWrites == WritesBeforeUrgent + static_cast<int>(batch));
      gNow += 1ULL;
      Store.FlushDueModules();
      assert(gWrites == WritesBeforeUrgent + static_cast<int>(batch) + 1);
    }

    Store.ReleaseAll();
    Store.LoadModuleCache(CefId, "libcef.dll", CfgHash, CefImageSize);
    for (uint32_t idx : {0u, 49u, 99u}) {
      const uint32_t Rva = 0x10000u + idx * 0x100u;
      auto Hit = Store.Lookup(CefId, CfgHash, Rva);
      assert(Hit.Block.has_value());
      assert(Hit.File->RawBytes.size() > 16u * 1024u * 1024u);
    }
    Store.ReleaseAll();
  }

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
                "-DFEX_PERSISTENT_BLOCK_CACHE_HOST_TEST=1",
                f"-I{inc_dir}", f"-I{xxh_inc}",
                str(src), str(w / "xxhash.o"), "-o", str(bin_path),
            ], check=True)
            res = subprocess.run([str(bin_path), str(cache_dir)], capture_output=True, text=True)
            if res.returncode: print(res.stdout, res.stderr)
            check(res.returncode == 0, "PersistentBlockCache.h C++20/UBSan unit tests (round-trip, ASLR, SMC, merge)")
        else:
            check(False, "host C++ compiler or xxhash.c available")


def run_production_relocation_tests(src: Path) -> None:
    """Compile actual patched PE collection and decoder interval bodies with host adapters."""
    image = (src / "Source/Windows/Common/ImageTracker.cpp").read_text()
    begin = image.index("static fextl::vector<std::pair<uint32_t, FEXCore::GuestRelocationType>> LoadImageRelocations(")
    collection = image[begin:image.index("ImageTracker::ImageTracker(", begin)]
    frontend = (src / "FEXCore/Source/Interface/Core/Frontend.cpp").read_text()
    begin = frontend.index("  if (Relocations && !Relocations->empty())")
    end = frontend.index("{", begin) + 1
    depth = 1
    while depth:
        depth += (frontend[end] == "{") - (frontend[end] == "}")
        end += 1
    interval = frontend[begin:end].replace(
        "const bool OfflineValidation = CTX->GetCodeCache().IsGeneratingCache || EnableCodeCacheValidation;", "")
    fixture = r'''
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <cstring>
#include <iterator>
#include <utility>
#include <vector>
namespace fextl { template<class T> using vector = std::vector<T>; }
namespace FEXCore { enum class GuestRelocationType : uint32_t { Rel32, Rel64, Skip }; }
using FEXCore::GuestRelocationType;
using HMODULE = void*;
using ULONG = uint32_t;
constexpr uint32_t IMAGE_SCN_MEM_EXECUTE = 0x20000000;
constexpr int IMAGE_DIRECTORY_ENTRY_BASERELOC = 5;
constexpr int IMAGE_REL_BASED_ABSOLUTE = 0, IMAGE_REL_BASED_HIGHLOW = 3, IMAGE_REL_BASED_DIR64 = 10;
struct IMAGE_BASE_RELOCATION { uint32_t VirtualAddress, SizeOfBlock; };
struct Section { struct { uint32_t VirtualSize; } Misc; uint32_t VirtualAddress, SizeOfRawData, Characteristics; };
struct ArchImageNtHeaders {
  struct { uint16_t NumberOfSections; } FileHeader;
  struct { uint32_t SizeOfImage; } OptionalHeader;
  Section Sections[2];
};
#define IMAGE_FIRST_SECTION(Nt) ((Nt)->Sections)
std::vector<uint32_t> RawRelocs;
void* RtlImageDirectoryEntryToData(HMODULE, bool, int, ULONG* Size) {
  *Size = static_cast<ULONG>(RawRelocs.size() * 4);
  return RawRelocs.data();
}
''' + collection + r'''
struct DecoderFixture {
  const std::vector<std::pair<uint32_t, GuestRelocationType>>* Relocations;
  uint64_t EntryPoint = 0x100000, SectionMinAddress = 0x100000, SectionMaxAddress = 0x110000;
  bool OfflineValidation = false, BlockUncacheable = false, HitBadRelocation = false;
  std::pair<uint64_t, bool> Read(uint64_t Address, uint8_t Size, uint64_t Res) {
''' + interval + r'''
    return {Res, false};
  }
};
int main() {
  ArchImageNtHeaders Nt {{2}, {0x5000}, {{{0x1000}, 0x1000, 0x1000, IMAGE_SCN_MEM_EXECUTE},
                                       {{0x1000}, 0x3000, 0x1000, 0}}};
  RawRelocs = {0x3000, 12, 0xA0103004, 0x1000, 20, 0x3104A110, 0x34003400, 0x00005200};
  auto R = LoadImageRelocations(&Nt, 0);
  assert(R.size() == 4);
  assert(R[0].first == 0x1104 && R[0].second == GuestRelocationType::Rel32);
  assert(R[1].first == 0x1110 && R[1].second == GuestRelocationType::Rel64);
  assert(R[2].first == 0x1200 && R[2].second == GuestRelocationType::Skip);
  assert(R[3].first == 0x1400 && R[3].second == GuestRelocationType::Skip);
  Nt.Sections[0].Characteristics = 0;
  assert(LoadImageRelocations(&Nt, 0).empty());
  Nt.Sections[0].Characteristics = IMAGE_SCN_MEM_EXECUTE;
  RawRelocs = {0x1000, 0};
  assert(LoadImageRelocations(&Nt, 0).empty());
  std::vector<std::pair<uint32_t, GuestRelocationType>> Relocs {{0x104, GuestRelocationType::Rel32},
                                                            {0x110, GuestRelocationType::Rel64}};
  DecoderFixture D {&Relocs};
  auto V = D.Read(0x100104, 4, 0x102000);
  assert(V.second && V.first == 0x2000 && !D.BlockUncacheable);
  V = D.Read(0x100110, 8, 0x104000);
  assert(V.second && V.first == 0x4000);
  for (auto [Address, Size] : std::vector<std::pair<uint64_t, uint8_t>>{{0x100105, 2}, {0x100102, 4}, {0x100104, 8}}) {
    D.BlockUncacheable = false;
    assert(!D.Read(Address, Size, 0).second && D.BlockUncacheable);
  }
  D.BlockUncacheable = false;
  assert(!D.Read(0x100108, 4, 9).second && !D.BlockUncacheable);
  D.OfflineValidation = true;
  D.Read(0x100105, 2, 9);
  assert(D.HitBadRelocation);
  Relocs.clear();
  D.BlockUncacheable = D.HitBadRelocation = false;
  assert(D.Read(0, 8, 123).first == 123 && !D.BlockUncacheable && !D.HitBadRelocation);
}
'''
    cpp = src.parent / "relocations.cpp"
    exe = src.parent / "relocations"
    cpp.write_text(fixture)
    subprocess.run([shutil.which("clang++"), "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-fsanitize=undefined", str(cpp), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
    check(True, "actual PE filter/sort and decoder interval bodies: code/data, duplicates, Rel32/64, overlap, offline and empty")


def run_patch_stack_check() -> None:
    patches = sorted((root / "build/fex-patches").glob("*.patch"))
    check(any(p.name == "0015-ios-persistent-block-cache.patch" for p in patches),
          "0015-ios-persistent-block-cache.patch exists")
    hdr_text = (root / "build/fex-patches/PersistentBlockCache.h").read_text(encoding="utf-8")
    check("fextl::FEXAlloc" in hdr_text, "PersistentBlockCache.h uses fextl::FEXAlloc inside FEX")
    check("thread_local" not in hdr_text and "std::to_string" not in hdr_text and "new ModuleCacheStore" not in hdr_text,
          "PersistentBlockCache.h avoids thread_local, std::to_string, and global new ModuleCacheStore")
    p0015_text = (root / "build/fex-patches/0015-ios-persistent-block-cache.patch").read_text(encoding="utf-8")
    added_lines = "\n".join(line[1:] for line in p0015_text.splitlines() if line.startswith("+") and not line.startswith("+++"))
    check("ScopedUnicodeString" not in added_lines,
          "0015 patch adds ZERO ScopedUnicodeString (Wine heap) allocations")
    check(added_lines.count("SetInternalIOGuard") >= 2 and added_lines.count("InternalBlockCacheIODepth") >= 2,
          "0015 patch wires SetInternalIOGuard and InternalBlockCacheIODepth in both ARM64EC and WoW64")
    check("Vector<BlockIndex> Blocks" in hdr_text and "sizeof(BlockIndex) == 8" in hdr_text and
          "std::lower_bound(File->Blocks.begin()" in hdr_text,
          "loaded block index uses 8-byte sorted entries and binary lookup")
    check("Out.Blocks.back().GuestEntryRVA >= View.Header.GuestEntryRVA" in hdr_text,
          "disk parser rejects duplicate and descending RVAs")
    check("Relocs->find" not in hdr_text and "std::lower_bound(Relocs->begin()" in hdr_text and
          "Relocations->find" not in added_lines and "Relocations->contains" not in added_lines,
          "hash and decoder use interval binary lookup without per-byte hash probes")
    check("ParseModuleFile(std::move(OutBytes)" not in hdr_text and "OutBytes.reserve(TargetSize)" in hdr_text,
          "flush reserves final size and builds its index without reparsing or rehashing output")
    check("ReadHeader" in hdr_text and "TryLockFile" in hdr_text and "RestoreStages" in hdr_text,
          "flush reuses unchanged snapshots, locks writer transactions and retains failed writes")
    check("std::has_unique_object_representations_v<ConfigFingerprint>" in hdr_text and "uint32_t TSCScale = 0;" in hdr_text,
          "ConfigFingerprint has explicit 64-byte layout with zero padding bytes")
    fex_dirty = subprocess.check_output(["git", "-C", str(root / "FEX"), "status", "--porcelain"], text=True).strip()
    check(fex_dirty == "", "FEX submodule working tree is clean")

    with tempfile.TemporaryDirectory(prefix="mdeck-patch-stack-") as tmp:
        src = Path(tmp) / "fex"
        src.mkdir()
        subprocess.run(["git", "init", "-q", str(src)], check=True)
        files = set(re.findall(r"^--- a/(.+)$", "".join(p.read_text() for p in patches), re.M))
        files.add("FEXCore/Source/Interface/Core/ArchHelpers/Arm64Emitter.cpp")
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
        if all_ok:
            run_production_relocation_tests(src)
            base = src / "FEXCore/Source/Interface/Core"
            emitter = (base / "ArchHelpers/Arm64Emitter.cpp").read_text()
            reloc = (base / "JIT/Arm64Relocations.cpp").read_text()
            image = (src / "Source/Windows/Common/ImageTracker.cpp").read_text()
            mapping = image[image.index("ImageTracker::HandleImageMap("):image.index("void ImageTracker::HandleImageUnmap(")]
            check("NOPPad = EnableCodeCaching;" in emitter and "PersistentBlockCache::Enabled()" not in emitter and
                  "PersistentBlockCache::Enabled() ? PadType::DOPAD : PadType::AUTOPAD" in reloc,
                  "only Guest RIP moves get persistent-cache DOPAD; ordinary AUTOPAD remains unchanged")
            check("IMAGE_SCN_MEM_EXECUTE" in image and "std::sort(Result.begin()" in image and
                  mapping.index("LoadImageRelocations(Nt, Address)") < mapping.index("CTX.GetCodeInvalidationMutex()"),
                  "PE relocation collection filters executable sections, sorts RVAs and runs before invalidation lock")
            check("fextl::vector<std::pair<uint32_t, GuestRelocationType>> Relocations" in
                  (src / "FEXCore/include/FEXCore/Core/CodeCache.h").read_text(),
                  "ExecutableFileInfo stores compact relocations with FEX allocator")
            core_text = (base / "Core.cpp").read_text()
            check("Fp.TSCScale = static_cast<uint32_t>(Config.TSCScale);" in core_text and
                  "IosSubfloorWindowForCode(GuestRIP, &Low, &Sz, &Real)" in core_text and
                  "!IosSubfloorBlock" in core_text,
                  "exact TSC scale hashed and runtime subfloor blocks excluded")
            jit_text = (base / "JIT/JIT.cpp").read_text()
            check("PatchArm64LdrUImm64Offset" in jit_text and
                  "CompactRelocType::GuestBaseMove" in jit_text and
                  "EmitIosTebTsdLoad(TmpReg.X(), TmpReg.X())" in emitter and
                  "EmitIosTebTsdLoad(TMP2, TMP2)" in (base / "JIT/MiscOps.cpp").read_text(),
                  "both TSD emit sites and guest-base relocation wired to persistent cache")
            branch_text = (base / "JIT/BranchOps.cpp").read_text()
            check("BlockUncacheable = true;" in branch_text.split("DEF_OP(ThreadRemoveCodeEntry) {", 1)[1].split("DEF_OP(", 1)[0],
                  "ThreadRemoveCodeEntry rejects persistent caching")
            check("KnownSection ? *KnownSection" in (base / "Frontend.cpp").read_text() and
                  "BlockCacheEligible && CacheConfigHash ? &CacheSection : nullptr" in core_text,
                  "decoder reuses both successful and missing section lookups from CompileCode")
            check("std::memset(&Fp, 0, sizeof(Fp));" in core_text and
                  "IosCallRetStackElided" in core_text and
                  "IosGuestBranchTraceEnabled" in core_text,
                  "GetPersistentBlockCacheConfigHash zeroes ConfigFingerprint and folds iOS JIT flags")
            inv_text = (src / "Source/Windows/Common/InvalidationTracker.cpp").read_text()
            check("Info.State == MEM_FREE || !Info.AllocationBase" in inv_text and
                  "XIntervals.Intersect(SectionInterval)" in inv_text and
                  "XIntervals.Intersect(FreeInterval)" in inv_text,
                  "InvalidationTracker guards empty section unmap and intersect-gates XIntervals removal")
            arm_mod = (src / "Source/Windows/ARM64EC/Module.cpp").read_text()
            miss_idx = arm_mod.index("[iOS-xquery] MISS")
            xquery_miss = arm_mod[max(0, miss_idx - 400) : miss_idx + 400]
            check("NtQueryVirtualMemory" in xquery_miss and "mbi_st=" in xquery_miss,
                  "[iOS-xquery] MISS queries page MBI state via NtQueryVirtualMemory")
            for arch in ("ARM64EC", "WOW64"):
                module = (src / f"Source/Windows/{arch}/Module.cpp").read_text()
                check(module.index("FlushAllModules();") < module.index("ReleaseAll();"),
                      f"{arch} process termination flushes then releases cache ownership")


def audit_dll(path: Path) -> dict:
    """Inspect symbols and direct/tail calls in persistent-cache functions."""
    syms = subprocess.check_output(["/usr/bin/objdump", "-t", str(path)], text=True, errors="replace")
    cache_syms = [line for line in syms.splitlines() if "PersistentBlockCache" in line]
    disasm = subprocess.check_output(["/usr/bin/objdump", "-d", str(path)], text=True, errors="replace")
    function = ""
    violations = []
    examined = 0
    for line in disasm.splitlines():
        label = re.match(r"^[0-9a-fA-F]+ <(.+)>:$", line)
        if label:
            function = label[1]
            if "PersistentBlockCache" in function:
                examined += 1
        if "PersistentBlockCache" not in function:
            continue
        target = re.search(r"\b(?:bl|b)\s+[^<]*<([^>]+)>", line)
        if target and re.match(r"^[#_]*(?:malloc|free|Znwm|RtlAllocateHeap|RtlCreateUnicodeStringFromAsciiz)(?:$|[+@])", target[1]):
            violations.append({"function": function, "call": line.strip()})
    return {
        "fexalloc_symbols": sum("N5fextl8FEXAlloc" in line for line in cache_syms),
        "stdalloc_symbols": sum("NSt3__19allocator" in line or "SaI" in line for line in cache_syms),
        "functions_disassembled": examined,
        "forbidden_direct_calls": violations,
    }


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
        allowed_static = {"ntdll.dll"} | ({"wow64.dll"} if rel.endswith("xtajit.dll") else set())
        disallowed = [d for d in imports if d not in allowed_static and not re.match(r"^api-ms-win-crt-.*\.dll$", d)]
        check(not disallowed, f"{label} imports stay within ntdll/crt/wow64 baseline ({imports})")
        audit = audit_dll(p)
        check(audit["functions_disassembled"] > 0 and not audit["forbidden_direct_calls"],
              f"{label} objdump audit: ZERO forbidden direct/tail heap calls ({audit['functions_disassembled']} functions)")
        objdump = shutil.which("objdump") or "/usr/bin/objdump"
        if Path(objdump).exists():
            syms = subprocess.check_output([objdump, "-t", str(p)], text=True, errors="replace")
            bcache_syms = [l for l in syms.splitlines() if "PersistentBlockCache" in l]
            check(any("N5fextl8FEXAlloc" in l for l in bcache_syms),
                  f"{label} instantiates PersistentBlockCache with fextl::FEXAlloc")
            std_alloc_syms = [l for l in bcache_syms if "NSt3__19allocator" in l]
            check(len(std_alloc_syms) == 0,
                  f"{label} has ZERO std::allocator instantiations in PersistentBlockCache ({len(std_alloc_syms)})")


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


if __name__ == "__main__":
    run_cpp_unit_tests()
    run_patch_stack_check()
    run_dll_checks()
    run_app_checks()

    print("FAIL" if failures else "PASS")
    sys.exit(1 if failures else 0)
