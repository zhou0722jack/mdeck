// SPDX-License-Identifier: MIT
// Madeira persistent per-module JIT block cache (`MADEIRA_FEX_BLOCK_CACHE`).
//
// Caches relocatable translated ARM64 blocks indexed by (PE FileId, ConfigHash,
// GuestRVA) inside `<prefix>/drive_c/users/madeira/AppData/Local/Madeira/FEXBlockCache/`
// as compact `.mbc` snapshot files. Zero disk I/O occurs under FEX locks.

#pragma once

#include <xxhash.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <span>
#include <string>
#include <string_view>
#include <unordered_map>
#include <utility>
#include <vector>

namespace FEXCore::PersistentBlockCache {

inline constexpr uint32_t kFormatMagic = 0x4342464Du; // 'MFBC' little-endian
inline constexpr uint32_t kFormatVersion = 1;
inline constexpr uint32_t kMaxGuestSpan = 65536;
inline constexpr uint32_t kMaxCodeSize = 256u * 1024u;
inline constexpr uint32_t kMaxEntryPoints = 4096;
inline constexpr uint32_t kMaxCodePages = 256;
inline constexpr uint32_t kMaxRelocations = 4096;
inline constexpr size_t kMaxModuleFileBytes = 32u * 1024u * 1024u;
inline constexpr size_t kMaxStagedModuleBytes = 24u * 1024u * 1024u;
inline constexpr uint64_t kFlushIntervalNs = 2000000000ULL;

// Relocation kinds supported cleanly by relocatable ARM64 block snapshots.
enum class CompactRelocType : uint8_t {
  NamedSymbolLiteral = 0, // 8-byte literal via GetNamedSymbolLiteral(Symbol)
  GuestRIPLiteral = 1,    // 8-byte literal: FileStartVA + TargetRVA
  GuestRIPMove = 2,       // 4-instruction LoadConstant(DOPAD): FileStartVA + TargetRVA
};

struct CompactReloc {
  uint32_t Offset;
  uint8_t Type;
  uint8_t RegIdx;
  uint16_t Pad;
  uint64_t TargetRVA;
};
static_assert(sizeof(CompactReloc) == 16, "CompactReloc must remain tightly packed");

struct BlockEntryOffset {
  uint32_t GuestRVA;
  uint32_t HostOffset;
};
static_assert(sizeof(BlockEntryOffset) == 8);

enum BlockFlagBits : uint32_t {
  kBlockFlagMonoHacks = 1u << 0,
};

struct FileHeader {
  uint32_t Magic;
  uint32_t Version;
  uint64_t FileId;
  uint64_t ConfigHash;
  uint32_t NumBlocks;
  uint32_t Flags;
  uint64_t PayloadSize;
  uint64_t PayloadCRC;
};
static_assert(sizeof(FileHeader) == 48);

struct BlockRecordHeader {
  uint32_t GuestEntryRVA;
  uint32_t GuestMinRVA;
  uint32_t GuestSpanLen;
  uint32_t BlockFlags;
  uint64_t GuestBytesHash;
  uint32_t CodeSize;
  uint32_t CodeOnlySize;
  uint32_t BlockBeginDelta;
  uint32_t Reserved;
  uint32_t NumEntryPoints;
  uint32_t NumCodePages;
  uint32_t NumRelocations;
  uint32_t Pad;
};
static_assert(sizeof(BlockRecordHeader) == 56);

// Subset of config/features impacting emitted ARM64 machine code layout.
struct ConfigFingerprint {
  uint32_t FormatVersion = kFormatVersion;
  uint32_t JITCodeHeaderSize = 0;
  uint32_t JITCodeTailSize = 0;
  uint32_t HostType = 0;
  uint32_t MaxInstPerBlock = 0;
  uint32_t SMCChecks = 0;
  uint32_t IosL1HashMode = 0;
  uint32_t Flags = 0;
  uint64_t HostFeatureBits = 0;
  uint8_t GitHash[20] = {};
};

inline uint64_t ComputeConfigHash(const ConfigFingerprint& Fp) {
  return XXH3_64bits(&Fp, sizeof(Fp));
}

inline bool Enabled() {
  static const bool Active = []() -> bool {
    const char* Opt = std::getenv("MADEIRA_FEX_BLOCK_CACHE");
    if (Opt && Opt[0] == '0' && Opt[1] == '\0') {
      return false;
    }
    if (const char* Ring = std::getenv("MADEIRA_BLOCK_RING"); Ring && Ring[0] && Ring[0] != '0') {
      return false;
    }
    if (const char* Wip = std::getenv("FEX_ENABLECODECACHINGWIP"); Wip && Wip[0] == '1') {
      return false;
    }
    if (const char* Val = std::getenv("FEX_ENABLECODECACHEVALIDATION"); Val && Val[0] == '1') {
      return false;
    }
    return true;
  }();
  return Active;
}

// Normalizes PE `.reloc` words relative to `FileStartVA` before hashing so ASLR
// shifts still hit cached blocks while SMC/unpacker writes always invalidate.
template<typename RelocMapT>
inline uint64_t ComputeNormalizedGuestHash(const uint8_t* GuestBytes,
                                           uint32_t MinRVA,
                                           uint32_t SpanLen,
                                           uint64_t FileStartVA,
                                           const RelocMapT* Relocs) {
  if (!GuestBytes || SpanLen == 0 || SpanLen > kMaxGuestSpan) {
    return 0;
  }
  if (!Relocs || Relocs->empty()) {
    return XXH3_64bits(GuestBytes, SpanLen);
  }

  thread_local std::vector<uint8_t> Scratch;
  Scratch.resize(SpanLen);
  std::memcpy(Scratch.data(), GuestBytes, SpanLen);

  // Check whether any relocation exists inside this block's guest byte window.
  // Checking only inside `[MinRVA, MinRVA + SpanLen)` is fast when iterating
  // blocks with typical span 8..512 bytes if `Relocs` lookup is O(1) vs size.
  if (SpanLen <= Relocs->size() * 2) {
    for (uint32_t Off = 0; Off < SpanLen; ++Off) {
      auto It = Relocs->find(MinRVA + Off);
      if (It == Relocs->end()) {
        continue;
      }
      const auto Kind = static_cast<uint32_t>(It->second);
      if (Kind == 0 && Off + 4 <= SpanLen) { // GuestRelocationType::Rel32
        uint32_t V = 0;
        std::memcpy(&V, Scratch.data() + Off, sizeof(V));
        V -= static_cast<uint32_t>(FileStartVA);
        std::memcpy(Scratch.data() + Off, &V, sizeof(V));
      } else if (Kind == 1 && Off + 8 <= SpanLen) { // GuestRelocationType::Rel64
        uint64_t V = 0;
        std::memcpy(&V, Scratch.data() + Off, sizeof(V));
        V -= FileStartVA;
        std::memcpy(Scratch.data() + Off, &V, sizeof(V));
      }
    }
  } else {
    for (const auto& [RelRVA, TypeVal] : *Relocs) {
      if (RelRVA < MinRVA || RelRVA >= MinRVA + SpanLen) {
        continue;
      }
      const uint32_t Off = RelRVA - MinRVA;
      const auto Kind = static_cast<uint32_t>(TypeVal);
      if (Kind == 0 && Off + 4 <= SpanLen) {
        uint32_t V = 0;
        std::memcpy(&V, Scratch.data() + Off, sizeof(V));
        V -= static_cast<uint32_t>(FileStartVA);
        std::memcpy(Scratch.data() + Off, &V, sizeof(V));
      } else if (Kind == 1 && Off + 8 <= SpanLen) {
        uint64_t V = 0;
        std::memcpy(&V, Scratch.data() + Off, sizeof(V));
        V -= FileStartVA;
        std::memcpy(Scratch.data() + Off, &V, sizeof(V));
      }
    }
  }

  return XXH3_64bits(Scratch.data(), SpanLen);
}

struct StagedBlock {
  BlockRecordHeader Header {};
  std::vector<BlockEntryOffset> EntryPoints;
  std::vector<uint32_t> CodePageRVAs;
  std::vector<CompactReloc> Relocations;
  std::vector<uint8_t> CodeBytes;

  size_t SerializedSize() const {
    return sizeof(BlockRecordHeader) +
           EntryPoints.size() * sizeof(BlockEntryOffset) +
           CodePageRVAs.size() * sizeof(uint32_t) +
           Relocations.size() * sizeof(CompactReloc) +
           CodeBytes.size();
  }
};

struct ParsedBlockView {
  BlockRecordHeader Header {};
  std::span<const BlockEntryOffset> EntryPoints;
  std::span<const uint32_t> CodePageRVAs;
  std::span<const CompactReloc> Relocations;
  std::span<const uint8_t> CodeBytes;

  size_t SerializedSize() const {
    return sizeof(BlockRecordHeader) +
           EntryPoints.size_bytes() +
           CodePageRVAs.size_bytes() +
           Relocations.size_bytes() +
           CodeBytes.size_bytes();
  }
};

struct LoadedModuleFile {
  std::vector<uint8_t> RawBytes;
  uint64_t FileId = 0;
  uint64_t ConfigHash = 0;
  std::unordered_map<uint32_t, ParsedBlockView> Blocks;
};

struct RawEntryPoint {
  uint64_t GuestRIP = 0;
  uint32_t HostOffset = 0;
};

struct RawRelocationInput {
  uint32_t Offset = 0;
  uint8_t RawType = 0;
  uint8_t RegOrSymbol = 0;
  uint64_t GuestRIPOrRVA = 0; // Already rebased (GuestRIP - FileStartVA) if GuestRIP_*
};

inline bool ValidateAndPackBlock(uint64_t GuestEntryVA,
                                 uint64_t GuestMinVA,
                                 uint32_t GuestSpanLen,
                                 uint64_t FileStartVA,
                                 uint64_t SectionEndVA,
                                 bool MonoHacksActive,
                                 uint64_t GuestBytesHash,
                                 uint32_t CodeSize,
                                 uint32_t CodeOnlySize,
                                 uint32_t BlockBeginDelta,
                                 std::span<const uint8_t> CodeBytes,
                                 std::span<const RawEntryPoint> EntryPoints,
                                 std::span<const uint64_t> CodePages,
                                 std::span<const RawRelocationInput> Relocations,
                                 StagedBlock& OutBlock) {
  if (FileStartVA >= SectionEndVA || GuestSpanLen == 0 || GuestSpanLen > kMaxGuestSpan) {
    return false;
  }
  const uint64_t ModuleSize = SectionEndVA - FileStartVA;
  if (GuestEntryVA < FileStartVA || GuestEntryVA >= SectionEndVA ||
      GuestMinVA < FileStartVA || (GuestMinVA - FileStartVA) + GuestSpanLen > ModuleSize) {
    return false;
  }
  if (GuestBytesHash == 0 || CodeSize == 0 || CodeSize > kMaxCodeSize || CodeBytes.size() != CodeSize ||
      BlockBeginDelta > CodeSize || CodeOnlySize > CodeSize - BlockBeginDelta) {
    return false;
  }
  if (EntryPoints.empty() || EntryPoints.size() > kMaxEntryPoints ||
      CodePages.empty() || CodePages.size() > kMaxCodePages ||
      Relocations.size() > kMaxRelocations) {
    return false;
  }

  OutBlock = {};
  OutBlock.Header.GuestEntryRVA = static_cast<uint32_t>(GuestEntryVA - FileStartVA);
  OutBlock.Header.GuestMinRVA = static_cast<uint32_t>(GuestMinVA - FileStartVA);
  OutBlock.Header.GuestSpanLen = GuestSpanLen;
  OutBlock.Header.BlockFlags = MonoHacksActive ? kBlockFlagMonoHacks : 0u;
  OutBlock.Header.GuestBytesHash = GuestBytesHash;
  OutBlock.Header.CodeSize = CodeSize;
  OutBlock.Header.CodeOnlySize = CodeOnlySize;
  OutBlock.Header.BlockBeginDelta = BlockBeginDelta;
  OutBlock.Header.NumEntryPoints = static_cast<uint32_t>(EntryPoints.size());
  OutBlock.Header.NumCodePages = static_cast<uint32_t>(CodePages.size());
  OutBlock.Header.NumRelocations = static_cast<uint32_t>(Relocations.size());

  bool FoundPrimaryEntry = false;
  OutBlock.EntryPoints.reserve(EntryPoints.size());
  for (const auto& Ep : EntryPoints) {
    if (Ep.GuestRIP < FileStartVA || Ep.GuestRIP >= SectionEndVA ||
        Ep.HostOffset < BlockBeginDelta || Ep.HostOffset >= CodeSize) {
      return false;
    }
    const uint32_t Rva = static_cast<uint32_t>(Ep.GuestRIP - FileStartVA);
    if (Rva == OutBlock.Header.GuestEntryRVA) {
      FoundPrimaryEntry = true;
    }
    OutBlock.EntryPoints.push_back({Rva, Ep.HostOffset});
  }
  if (!FoundPrimaryEntry) {
    return false;
  }

  OutBlock.CodePageRVAs.reserve(CodePages.size());
  for (uint64_t PageVA : CodePages) {
    if (PageVA < FileStartVA || PageVA >= SectionEndVA) {
      return false;
    }
    OutBlock.CodePageRVAs.push_back(static_cast<uint32_t>(PageVA - FileStartVA));
  }

  OutBlock.Relocations.reserve(Relocations.size());
  for (const auto& R : Relocations) {
    CompactReloc Cr {};
    Cr.Offset = R.Offset;
    Cr.RegIdx = R.RegOrSymbol;
    Cr.TargetRVA = 0;

    // FEXCore::CPU::RelocationTypes:
    //   0 = RELOC_NAMED_SYMBOL_LITERAL
    //   1 = RELOC_NAMED_THUNK_MOVE (reject)
    //   2 = RELOC_GUEST_RIP_LITERAL
    //   3 = RELOC_GUEST_RIP_MOVE
    if (R.RawType == 0) {
      if ((R.Offset & 3u) != 0 || R.Offset + 8u > CodeSize) return false;
      Cr.Type = static_cast<uint8_t>(CompactRelocType::NamedSymbolLiteral);
    } else if (R.RawType == 2) {
      if ((R.Offset & 3u) != 0 || R.Offset + 8u > CodeSize || R.GuestRIPOrRVA >= ModuleSize) return false;
      Cr.Type = static_cast<uint8_t>(CompactRelocType::GuestRIPLiteral);
      Cr.TargetRVA = R.GuestRIPOrRVA;
    } else if (R.RawType == 3) {
      if ((R.Offset & 3u) != 0 || R.Offset + 16u > CodeSize || R.GuestRIPOrRVA >= ModuleSize) return false;
      Cr.Type = static_cast<uint8_t>(CompactRelocType::GuestRIPMove);
      Cr.TargetRVA = R.GuestRIPOrRVA;
    } else {
      return false;
    }
    OutBlock.Relocations.push_back(Cr);
  }

  OutBlock.CodeBytes.assign(CodeBytes.begin(), CodeBytes.end());
  return true;
}

inline bool ValidateParsedBlockBounds(const BlockRecordHeader& H,
                                      std::span<const BlockEntryOffset> EntryPoints,
                                      std::span<const CompactReloc> Relocs) {
  if (H.GuestSpanLen == 0 || H.GuestSpanLen > kMaxGuestSpan ||
      H.CodeSize == 0 || H.CodeSize > kMaxCodeSize ||
      H.BlockBeginDelta > H.CodeSize || H.CodeOnlySize > H.CodeSize - H.BlockBeginDelta ||
      H.GuestBytesHash == 0 || H.NumEntryPoints == 0 || H.NumCodePages == 0) {
    return false;
  }
  bool HasPrimary = false;
  for (const auto& Ep : EntryPoints) {
    if (Ep.HostOffset < H.BlockBeginDelta || Ep.HostOffset >= H.CodeSize) {
      return false;
    }
    if (Ep.GuestRVA == H.GuestEntryRVA) {
      HasPrimary = true;
    }
  }
  if (!HasPrimary) {
    return false;
  }
  for (const auto& R : Relocs) {
    if ((R.Offset & 3u) != 0) {
      return false;
    }
    if (R.Type == static_cast<uint8_t>(CompactRelocType::NamedSymbolLiteral) ||
        R.Type == static_cast<uint8_t>(CompactRelocType::GuestRIPLiteral)) {
      if (R.Offset + 8u > H.CodeSize) return false;
    } else if (R.Type == static_cast<uint8_t>(CompactRelocType::GuestRIPMove)) {
      if (R.Offset + 16u > H.CodeSize) return false;
    } else {
      return false;
    }
  }
  return true;
}

inline bool ParseModuleFile(std::vector<uint8_t>&& RawBytes,
                            uint64_t ExpectedFileId,
                            uint64_t ExpectedConfigHash,
                            LoadedModuleFile& Out) {
  Out = {};
  if (RawBytes.size() < sizeof(FileHeader) || RawBytes.size() > kMaxModuleFileBytes) {
    return false;
  }

  FileHeader Hdr {};
  std::memcpy(&Hdr, RawBytes.data(), sizeof(Hdr));
  if (Hdr.Magic != kFormatMagic || Hdr.Version != kFormatVersion ||
      Hdr.FileId != ExpectedFileId || Hdr.ConfigHash != ExpectedConfigHash) {
    return false;
  }
  if (Hdr.PayloadSize != RawBytes.size() - sizeof(FileHeader)) {
    return false;
  }
  const uint8_t* Payload = RawBytes.data() + sizeof(FileHeader);
  if (XXH3_64bits(Payload, Hdr.PayloadSize) != Hdr.PayloadCRC) {
    return false;
  }

  Out.RawBytes = std::move(RawBytes);
  Out.FileId = Hdr.FileId;
  Out.ConfigHash = Hdr.ConfigHash;
  Out.Blocks.reserve(Hdr.NumBlocks);

  const uint8_t* Cur = Out.RawBytes.data() + sizeof(FileHeader);
  const uint8_t* End = Out.RawBytes.data() + Out.RawBytes.size();

  for (uint32_t i = 0; i < Hdr.NumBlocks; ++i) {
    if (static_cast<size_t>(End - Cur) < sizeof(BlockRecordHeader)) {
      Out = {};
      return false;
    }
    ParsedBlockView View {};
    std::memcpy(&View.Header, Cur, sizeof(BlockRecordHeader));
    Cur += sizeof(BlockRecordHeader);

    if (View.Header.NumEntryPoints > kMaxEntryPoints ||
        View.Header.NumCodePages > kMaxCodePages ||
        View.Header.NumRelocations > kMaxRelocations ||
        View.Header.CodeSize > kMaxCodeSize) {
      Out = {};
      return false;
    }

    const size_t EpBytes = static_cast<size_t>(View.Header.NumEntryPoints) * sizeof(BlockEntryOffset);
    const size_t CpBytes = static_cast<size_t>(View.Header.NumCodePages) * sizeof(uint32_t);
    const size_t RelocBytes = static_cast<size_t>(View.Header.NumRelocations) * sizeof(CompactReloc);
    const size_t CodeLen = View.Header.CodeSize;
    const size_t Need = EpBytes + CpBytes + RelocBytes + CodeLen;
    if (Need > static_cast<size_t>(End - Cur)) {
      Out = {};
      return false;
    }

    // Copy/align via pointers only using unaligned-safe types? ARM64 allows
    // unaligned accesses, wait — pack serialized blocks sequentially in RawBytes
    // and ensure FileHeader is 40 bytes (multiple of 8), BlockRecordHeader is 56 bytes
    // (multiple of 8), BlockEntryOffset is 8 bytes, CompactReloc is 16 bytes;
    // align serialized CodeBytes to 8 bytes? Wait: serialized structs may have
    // odd NumCodePages (4 bytes), so CodeSize bytes can break 8-byte alignment for
    // subsequent BlockRecordHeader unless padded!
    // NOTE: C++ callers using spans of structs require natural alignment under UBSan,
    // so SerializeModuleFile pads every block record end to an 8-byte boundary and
    // ParseModuleFile consumes that exact padding (`AlignUp(Need, 8)`? Wait: let's keep
    // CodePageRVAs always 4-byte count or pad block records!). Actually if we pad the
    // end of each block to 8 bytes (and CpBytes only offsets Relocations by 4 bytes when odd):
    // Wait: why not check/require `Cur` alignment OR store `uint32_t CodePageRVAs` AFTER `Relocations`
    // and BEFORE `CodeBytes`?! Look how clean ordering is:
    //   FileHeader (40, %8 == 0)
    //   BlockRecordHeader (56, %8 == 0)
    //   BlockEntryOffset[NumEntryPoints] (8 * N, %8 == 0)
    //   CompactReloc[NumRelocations] (16 * N, %8 == 0)
    //   uint32_t CodePageRVAs[NumCodePages] (4 * N, %4 == 0)
    //   uint8_t CodeBytes[CodeSize] (1 * N)
    //   uint8_t PadTo8 (0..7 bytes)
    // Look! With that exact order EVERY single struct span is 100% naturally aligned!
    View.EntryPoints = {reinterpret_cast<const BlockEntryOffset*>(Cur), View.Header.NumEntryPoints};
    Cur += EpBytes;
    View.Relocations = {reinterpret_cast<const CompactReloc*>(Cur), View.Header.NumRelocations};
    Cur += RelocBytes;
    View.CodePageRVAs = {reinterpret_cast<const uint32_t*>(Cur), View.Header.NumCodePages};
    Cur += CpBytes;
    View.CodeBytes = {Cur, CodeLen};
    Cur += CodeLen;

    const size_t RecLen = sizeof(BlockRecordHeader) + Need;
    const size_t Pad = (8u - (RecLen & 7u)) & 7u;
    if (Pad > static_cast<size_t>(End - Cur)) {
      Out = {};
      return false;
    }
    Cur += Pad;

    if (!ValidateParsedBlockBounds(View.Header, View.EntryPoints, View.Relocations)) {
      Out = {};
      return false;
    }
    Out.Blocks.emplace(View.Header.GuestEntryRVA, View);
  }

  return Cur == End;
}

template<typename EmitFn>
inline void AppendMergedRecord(std::vector<uint8_t>& Buf, EmitFn&& Fn) {
  const size_t Before = Buf.size();
  Fn(Buf);
  const size_t RecLen = Buf.size() - Before;
  const size_t Pad = (8u - (RecLen & 7u)) & 7u;
  if (Pad) {
    Buf.resize(Buf.size() + Pad, 0);
  }
}

inline void SerializeParsedView(std::vector<uint8_t>& Buf, const ParsedBlockView& B) {
  AppendMergedRecord(Buf, [&](std::vector<uint8_t>& Out) {
    const auto* H = reinterpret_cast<const uint8_t*>(&B.Header);
    Out.insert(Out.end(), H, H + sizeof(B.Header));
    const auto* Ep = reinterpret_cast<const uint8_t*>(B.EntryPoints.data());
    Out.insert(Out.end(), Ep, Ep + B.EntryPoints.size_bytes());
    const auto* Rel = reinterpret_cast<const uint8_t*>(B.Relocations.data());
    Out.insert(Out.end(), Rel, Rel + B.Relocations.size_bytes());
    const auto* Cp = reinterpret_cast<const uint8_t*>(B.CodePageRVAs.data());
    Out.insert(Out.end(), Cp, Cp + B.CodePageRVAs.size_bytes());
    Out.insert(Out.end(), B.CodeBytes.begin(), B.CodeBytes.end());
  });
}

inline void SerializeStagedBlock(std::vector<uint8_t>& Buf, const StagedBlock& B) {
  AppendMergedRecord(Buf, [&](std::vector<uint8_t>& Out) {
    const auto* H = reinterpret_cast<const uint8_t*>(&B.Header);
    Out.insert(Out.end(), H, H + sizeof(B.Header));
    const auto* Ep = reinterpret_cast<const uint8_t*>(B.EntryPoints.data());
    Out.insert(Out.end(), Ep, Ep + B.EntryPoints.size() * sizeof(BlockEntryOffset));
    const auto* Rel = reinterpret_cast<const uint8_t*>(B.Relocations.data());
    Out.insert(Out.end(), Rel, Rel + B.Relocations.size() * sizeof(CompactReloc));
    const auto* Cp = reinterpret_cast<const uint8_t*>(B.CodePageRVAs.data());
    Out.insert(Out.end(), Cp, Cp + B.CodePageRVAs.size() * sizeof(uint32_t));
    Out.insert(Out.end(), B.CodeBytes.begin(), B.CodeBytes.end());
  });
}

inline bool SerializeModuleFile(uint64_t FileId,
                                uint64_t ConfigHash,
                                const LoadedModuleFile* DiskFile,
                                const LoadedModuleFile* MemFile,
                                const std::vector<StagedBlock>& Staged,
                                std::vector<uint8_t>& OutBytes) {
  // Deduplicate by GuestEntryRVA with priority: Staged > MemFile > DiskFile,
  // emitting in deterministic sorted order while honoring kMaxModuleFileBytes.
  enum class SourceKind : uint8_t { Disk = 0, Mem = 1, Stage = 2 };
  struct EntryRef {
    uint32_t RVA;
    SourceKind Kind;
    const ParsedBlockView* View = nullptr;
    const StagedBlock* Stg = nullptr;
  };
  std::unordered_map<uint32_t, EntryRef> Merged;
  if (DiskFile) {
    for (const auto& [Rva, View] : DiskFile->Blocks) {
      Merged[Rva] = {Rva, SourceKind::Disk, &View, nullptr};
    }
  }
  if (MemFile) {
    for (const auto& [Rva, View] : MemFile->Blocks) {
      Merged[Rva] = {Rva, SourceKind::Mem, &View, nullptr};
    }
  }
  for (const auto& Sb : Staged) {
    Merged[Sb.Header.GuestEntryRVA] = {Sb.Header.GuestEntryRVA, SourceKind::Stage, nullptr, &Sb};
  }
  if (Merged.empty()) {
    return false;
  }

  std::vector<EntryRef> Sorted;
  Sorted.reserve(Merged.size());
  for (const auto& [Rva, Ref] : Merged) {
    Sorted.push_back(Ref);
  }
  std::sort(Sorted.begin(), Sorted.end(), [](const EntryRef& a, const EntryRef& b) {
    return a.RVA < b.RVA;
  });

  OutBytes.clear();
  OutBytes.resize(sizeof(FileHeader), 0);

  uint32_t WrittenBlocks = 0;
  for (const auto& Ref : Sorted) {
    const size_t RawRec = Ref.Stg ? Ref.Stg->SerializedSize() : Ref.View->SerializedSize();
    const size_t PaddedRec = (RawRec + 7u) & ~size_t(7u);
    if (OutBytes.size() + PaddedRec > kMaxModuleFileBytes) {
      break;
    }
    if (Ref.Stg) {
      SerializeStagedBlock(OutBytes, *Ref.Stg);
    } else {
      SerializeParsedView(OutBytes, *Ref.View);
    }
    ++WrittenBlocks;
  }

  if (WrittenBlocks == 0) {
    OutBytes.clear();
    return false;
  }

  FileHeader Hdr {};
  Hdr.Magic = kFormatMagic;
  Hdr.Version = kFormatVersion;
  Hdr.FileId = FileId;
  Hdr.ConfigHash = ConfigHash;
  Hdr.NumBlocks = WrittenBlocks;
  Hdr.Flags = 0;
  Hdr.PayloadSize = OutBytes.size() - sizeof(FileHeader);
  Hdr.PayloadCRC = XXH3_64bits(OutBytes.data() + sizeof(FileHeader), Hdr.PayloadSize);
  std::memcpy(OutBytes.data(), &Hdr, sizeof(Hdr));
  return true;
}

// Abstract host file-I/O hooks supplied by Windows `ImageTracker` (pure NT API)
// or host test harnesses so FEXCore remains 100% free of Win32 header includes.
struct PlatformIOHooks {
  bool (*ReadFile)(std::string_view Path, std::vector<uint8_t>& OutBytes) = nullptr;
  bool (*AtomicWriteFile)(std::string_view Dir, std::string_view FileName, std::span<const uint8_t> Data) = nullptr;
  std::string (*ResolveCacheDir)() = nullptr;
  uint64_t (*MonotonicTimeNs)() = nullptr;
  void (*LogLine)(bool Error, std::string_view Msg) = nullptr;
};

struct ModuleCacheEntry {
  uint64_t FileId = 0;
  uint64_t ConfigHash = 0;
  std::string ModuleName;
  std::string CacheDir;
  std::string CacheFileName;

  mutable std::shared_mutex LoadedMutex;
  std::shared_ptr<const LoadedModuleFile> LoadedData;

  std::mutex StageMutex;
  std::vector<StagedBlock> StagedBlocks;
  std::unordered_map<uint32_t, size_t> StagedIndex;
  size_t StagedBytes = 0;
  std::atomic<uint32_t> NextFlushThreshold {256};
  std::atomic<uint64_t> LastFlushNs {0};
  std::atomic<bool> FlushDue {false};

  std::mutex FlushMutex;

  std::atomic<uint64_t> Hits {0};
  std::atomic<uint64_t> Misses {0};
  std::atomic<uint64_t> HashRejects {0};
  std::atomic<uint64_t> Saved {0};
};

class ModuleCacheStore {
public:
  static ModuleCacheStore& Instance() {
    static ModuleCacheStore* Singleton = new ModuleCacheStore();
    return *Singleton;
  }

  void RegisterPlatformIO(const PlatformIOHooks& Hooks) {
    std::scoped_lock lk(IOMutex);
    IO = Hooks;
    if (IO.ResolveCacheDir) {
      ResolvedDir = IO.ResolveCacheDir();
    }
  }

  static std::string JoinDirFile(std::string_view Dir, std::string_view FileName) {
    std::string FullPath(Dir);
    if (!FullPath.empty() && FullPath.back() != '\\' && FullPath.back() != '/') {
      const bool UseSlash = FullPath.find('/') != std::string::npos && FullPath.find('\\') == std::string::npos;
      FullPath.push_back(UseSlash ? '/' : '\\');
    }
    FullPath.append(FileName);
    return FullPath;
  }

  static std::string BuildCacheFileName(std::string_view ModuleName, uint64_t FileId, uint64_t ConfigHash) {
    std::string Clean;
    Clean.reserve(ModuleName.size() + 48);
    for (char C : ModuleName) {
      if ((C >= 'a' && C <= 'z') || (C >= '0' && C <= '9') || C == '.' || C == '_' || C == '-') {
        Clean.push_back(C);
      } else if (C >= 'A' && C <= 'Z') {
        Clean.push_back(static_cast<char>(C + ('a' - 'A')));
      } else {
        Clean.push_back('_');
      }
    }
    if (Clean.empty()) {
      Clean = "module";
    }
    char Hex[48];
    std::snprintf(Hex, sizeof(Hex), "-%016llx-%016llx.mbc",
                  static_cast<unsigned long long>(FileId),
                  static_cast<unsigned long long>(ConfigHash));
    Clean += Hex;
    return Clean;
  }

  // Must NEVER be called with FEX locks held!
  void LoadModuleCache(uint64_t FileId, std::string_view ModuleName, uint64_t ConfigHash) {
    if (!Enabled() || !FileId || FileId == ~0ULL || !ConfigHash) {
      return;
    }

    PlatformIOHooks LocalIO;
    std::string Dir;
    {
      std::scoped_lock lk(IOMutex);
      LocalIO = IO;
      if (ResolvedDir.empty() && LocalIO.ResolveCacheDir) {
        ResolvedDir = LocalIO.ResolveCacheDir();
      }
      Dir = ResolvedDir;
    }

    if (Dir.empty()) {
      return;
    }

    const std::string FileName = BuildCacheFileName(ModuleName, FileId, ConfigHash);
    auto Entry = GetOrCreateEntry(FileId, ConfigHash, ModuleName, Dir, FileName);

    {
      std::shared_lock lk(Entry->LoadedMutex);
      if (Entry->LoadedData) {
        return;
      }
    }

    if (!LocalIO.ReadFile) {
      return;
    }

    std::vector<uint8_t> Bytes;
    const std::string FullPath = JoinDirFile(Dir, FileName);

    if (!LocalIO.ReadFile(FullPath, Bytes)) {
      return;
    }

    auto Parsed = std::make_shared<LoadedModuleFile>();
    if (!ParseModuleFile(std::move(Bytes), FileId, ConfigHash, *Parsed)) {
      Log(LocalIO, true, "corrupt/stale cache ignored: " + FileName);
      return;
    }

    const size_t Count = Parsed->Blocks.size();
    const size_t FileKB = (Parsed->RawBytes.size() + 1023) / 1024;
    {
      std::unique_lock lk(Entry->LoadedMutex);
      if (!Entry->LoadedData) {
        Entry->LoadedData = std::move(Parsed);
      }
    }
    Log(LocalIO, false, "loaded " + std::string(ModuleName) + " (" + std::to_string(Count) +
                            " blocks, " + std::to_string(FileKB) + " KB)");
  }

  struct LookupResult {
    std::shared_ptr<const LoadedModuleFile> File;
    const ParsedBlockView* Block = nullptr;
  };

  LookupResult Lookup(uint64_t FileId, uint64_t ConfigHash, uint32_t GuestRVA) {
    if (!FileId || !ConfigHash) {
      return {};
    }
    auto Entry = FindEntry(FileId, ConfigHash);
    if (!Entry) {
      return {};
    }

    std::shared_ptr<const LoadedModuleFile> File;
    {
      std::shared_lock lk(Entry->LoadedMutex);
      File = Entry->LoadedData;
    }
    if (!File) {
      Entry->Misses.fetch_add(1, std::memory_order_relaxed);
      return {};
    }

    auto It = File->Blocks.find(GuestRVA);
    if (It == File->Blocks.end()) {
      Entry->Misses.fetch_add(1, std::memory_order_relaxed);
      return {};
    }

    return {std::move(File), &It->second};
  }

  void RecordHit(uint64_t FileId, uint64_t ConfigHash) {
    if (auto Entry = FindEntry(FileId, ConfigHash)) {
      Entry->Hits.fetch_add(1, std::memory_order_relaxed);
    }
  }

  void RecordHashReject(uint64_t FileId, uint64_t ConfigHash) {
    if (auto Entry = FindEntry(FileId, ConfigHash)) {
      Entry->HashRejects.fetch_add(1, std::memory_order_relaxed);
    }
  }

  void StageBlock(uint64_t FileId, uint64_t ConfigHash, StagedBlock&& Block) {
    auto Entry = FindEntry(FileId, ConfigHash);
    if (!Entry) {
      return;
    }

    const size_t AddBytes = Block.SerializedSize();
    {
      std::scoped_lock lk(Entry->StageMutex);
      if (Entry->StagedBytes + AddBytes > kMaxStagedModuleBytes) {
        return;
      }
      const uint32_t Rva = Block.Header.GuestEntryRVA;
      auto It = Entry->StagedIndex.find(Rva);
      if (It != Entry->StagedIndex.end()) {
        const size_t OldBytes = Entry->StagedBlocks[It->second].SerializedSize();
        Entry->StagedBlocks[It->second] = std::move(Block);
        Entry->StagedBytes = Entry->StagedBytes - OldBytes + AddBytes;
      } else {
        Entry->StagedIndex.emplace(Rva, Entry->StagedBlocks.size());
        Entry->StagedBlocks.push_back(std::move(Block));
        Entry->StagedBytes += AddBytes;
      }

      const uint64_t TotalSaved = Entry->Saved.fetch_add(1, std::memory_order_relaxed) + 1;
      const uint32_t Thresh = Entry->NextFlushThreshold.load(std::memory_order_relaxed);
      if (TotalSaved >= Thresh) {
        Entry->FlushDue.store(true, std::memory_order_release);
        AnyDue.store(true, std::memory_order_release);
      }
    }
  }

  bool HasFlushDue() const {
    return AnyDue.load(std::memory_order_acquire);
  }

  void FlushDueModules() {
    if (!AnyDue.exchange(false, std::memory_order_acq_rel)) {
      return;
    }
    auto Snapshot = AllEntries();
    const uint64_t NowNs = Now();
    for (const auto& Entry : Snapshot) {
      if (!Entry->FlushDue.load(std::memory_order_acquire)) {
        continue;
      }
      const uint64_t Prev = Entry->LastFlushNs.load(std::memory_order_relaxed);
      if (Prev != 0 && NowNs > Prev && (NowNs - Prev) < kFlushIntervalNs) {
        AnyDue.store(true, std::memory_order_release);
        continue;
      }
      FlushEntryImpl(Entry, false, NowNs);
    }
  }

  void FlushModule(uint64_t FileId, uint64_t ConfigHash) {
    if (auto Entry = FindEntry(FileId, ConfigHash)) {
      FlushEntryImpl(Entry, true, Now());
    }
  }

  void FlushAllModules() {
    AnyDue.store(false, std::memory_order_release);
    auto Snapshot = AllEntries();
    const uint64_t NowNs = Now();
    for (const auto& Entry : Snapshot) {
      FlushEntryImpl(Entry, true, NowNs);
    }
  }

private:
  ModuleCacheStore() = default;

  static uint64_t KeyHash(uint64_t FileId, uint64_t ConfigHash) {
    return FileId ^ (ConfigHash * 0x9E3779B97F4A7C15ULL);
  }

  struct CacheKey {
    uint64_t FileId;
    uint64_t ConfigHash;
    bool operator==(const CacheKey&) const = default;
  };
  struct CacheKeyHash {
    size_t operator()(const CacheKey& K) const noexcept {
      return static_cast<size_t>(KeyHash(K.FileId, K.ConfigHash));
    }
  };

  std::shared_ptr<ModuleCacheEntry> FindEntry(uint64_t FileId, uint64_t ConfigHash) {
    std::shared_lock lk(RegistryMutex);
    auto It = Entries.find({FileId, ConfigHash});
    return (It != Entries.end()) ? It->second : nullptr;
  }

  std::shared_ptr<ModuleCacheEntry> GetOrCreateEntry(uint64_t FileId,
                                                     uint64_t ConfigHash,
                                                     std::string_view ModuleName,
                                                     const std::string& Dir,
                                                     const std::string& FileName) {
    {
      std::shared_lock lk(RegistryMutex);
      auto It = Entries.find({FileId, ConfigHash});
      if (It != Entries.end()) {
        return It->second;
      }
    }
    std::unique_lock lk(RegistryMutex);
    auto& Slot = Entries[{FileId, ConfigHash}];
    if (!Slot) {
      Slot = std::make_shared<ModuleCacheEntry>();
      Slot->FileId = FileId;
      Slot->ConfigHash = ConfigHash;
      Slot->ModuleName.assign(ModuleName);
      Slot->CacheDir = Dir;
      Slot->CacheFileName = FileName;
    }
    return Slot;
  }

  std::vector<std::shared_ptr<ModuleCacheEntry>> AllEntries() {
    std::shared_lock lk(RegistryMutex);
    std::vector<std::shared_ptr<ModuleCacheEntry>> Out;
    Out.reserve(Entries.size());
    for (const auto& [K, V] : Entries) {
      Out.push_back(V);
    }
    return Out;
  }

  uint64_t Now() {
    std::scoped_lock lk(IOMutex);
    return IO.MonotonicTimeNs ? IO.MonotonicTimeNs() : 0;
  }

  static void Log(const PlatformIOHooks& LocalIO, bool Err, const std::string& Msg) {
    if (LocalIO.LogLine) {
      LocalIO.LogLine(Err, Msg);
    }
  }

  void FlushEntryImpl(const std::shared_ptr<ModuleCacheEntry>& Entry, bool Force, uint64_t NowNs) {
    PlatformIOHooks LocalIO;
    {
      std::scoped_lock lk(IOMutex);
      LocalIO = IO;
    }
    if (!LocalIO.AtomicWriteFile) {
      return;
    }

    std::unique_lock flushLk(Entry->FlushMutex, std::defer_lock);
    if (Force) {
      flushLk.lock();
    } else if (!flushLk.try_lock()) {
      return;
    }

    std::vector<StagedBlock> ToFlush;
    {
      std::scoped_lock lk(Entry->StageMutex);
      if (Entry->StagedBlocks.empty()) {
        Entry->FlushDue.store(false, std::memory_order_release);
        return;
      }
      ToFlush.swap(Entry->StagedBlocks);
      Entry->StagedIndex.clear();
      Entry->StagedBytes = 0;
      Entry->FlushDue.store(false, std::memory_order_release);

      const uint64_t Saved = Entry->Saved.load(std::memory_order_relaxed);
      uint32_t Next = 4096;
      if (Saved < 256) Next = 256;
      else if (Saved < 1024) Next = 1024;
      else if (Saved < 2048) Next = 2048;
      else Next = static_cast<uint32_t>(Saved + 4096);
      Entry->NextFlushThreshold.store(Next, std::memory_order_relaxed);
      if (NowNs) Entry->LastFlushNs.store(NowNs, std::memory_order_relaxed);
    }

    std::shared_ptr<const LoadedModuleFile> MemFile;
    {
      std::shared_lock lk(Entry->LoadedMutex);
      MemFile = Entry->LoadedData;
    }

    // Re-read current disk cache outside all FEX locks so concurrent processes
    // sharing DLLs (e.g. multiple steamwebhelper.exe CEF processes) merge cleanly.
    std::unique_ptr<LoadedModuleFile> DiskFile;
    if (LocalIO.ReadFile && !Entry->CacheDir.empty()) {
      const std::string FullPath = JoinDirFile(Entry->CacheDir, Entry->CacheFileName);
      std::vector<uint8_t> DiskBytes;
      if (LocalIO.ReadFile(FullPath, DiskBytes)) {
        auto ParsedDisk = std::make_unique<LoadedModuleFile>();
        if (ParseModuleFile(std::move(DiskBytes), Entry->FileId, Entry->ConfigHash, *ParsedDisk)) {
          DiskFile = std::move(ParsedDisk);
        }
      }
    }

    std::vector<uint8_t> OutBytes;
    if (!SerializeModuleFile(Entry->FileId, Entry->ConfigHash, DiskFile.get(), MemFile.get(), ToFlush, OutBytes)) {
      return;
    }

    if (!LocalIO.AtomicWriteFile(Entry->CacheDir, Entry->CacheFileName, OutBytes)) {
      Log(LocalIO, true, "flush failed: " + Entry->CacheFileName);
      return;
    }

    auto NewMem = std::make_shared<LoadedModuleFile>();
    std::vector<uint8_t> Copy = OutBytes;
    const size_t OutKB = (OutBytes.size() + 1023) / 1024;
    if (ParseModuleFile(std::move(Copy), Entry->FileId, Entry->ConfigHash, *NewMem)) {
      const size_t TotalBlocks = NewMem->Blocks.size();
      {
        std::unique_lock lk(Entry->LoadedMutex);
        Entry->LoadedData = std::move(NewMem);
      }
      Log(LocalIO, false, "flushed " + Entry->ModuleName + ": +" + std::to_string(ToFlush.size()) +
                              " staged, total=" + std::to_string(TotalBlocks) + " blocks (" +
                              std::to_string(OutKB) + " KB, hits=" +
                              std::to_string(Entry->Hits.load(std::memory_order_relaxed)) +
                              ", hash_reject=" +
                              std::to_string(Entry->HashRejects.load(std::memory_order_relaxed)) + ")");
    }
  }

  mutable std::shared_mutex RegistryMutex;
  std::unordered_map<CacheKey, std::shared_ptr<ModuleCacheEntry>, CacheKeyHash> Entries;
  std::mutex IOMutex;
  PlatformIOHooks IO {};
  std::string ResolvedDir;
  std::atomic<bool> AnyDue {false};
};

} // namespace FEXCore::PersistentBlockCache
