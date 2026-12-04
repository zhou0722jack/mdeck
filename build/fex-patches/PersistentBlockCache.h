// SPDX-License-Identifier: MIT
// Madeira persistent per-module JIT block cache (`MADEIRA_FEX_BLOCK_CACHE`).
//
// Caches relocatable translated ARM64 blocks indexed by (PE FileId, ConfigHash,
// GuestRVA) inside `<prefix>/drive_c/users/madeira/AppData/Local/Madeira/FEXBlockCache/`
// as compact `.mbc` snapshot files. Zero disk I/O occurs under FEX locks, and all
// dynamic containers route through `fextl::FEXAlloc` so FEX never touches Wine's
// process heap (`GetProcessHeap()`) while holding `CodeInvalidationMutex`.

#pragma once

#include <xxhash.h>

#if !defined(FEX_PERSISTENT_BLOCK_CACHE_HOST_TEST) && defined(__has_include)
#if __has_include(<FEXCore/fextl/allocator.h>)
#define FEX_PERSISTENT_BLOCK_CACHE_USE_FEXTL 1
#include <FEXCore/fextl/allocator.h>
#endif
#endif

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <optional>
#include <shared_mutex>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <unordered_map>
#include <utility>
#include <vector>

namespace FEXCore::PersistentBlockCache {

#ifdef FEX_PERSISTENT_BLOCK_CACHE_USE_FEXTL
template<typename T>
using Alloc = fextl::FEXAlloc<T>;
#else
template<typename T>
using Alloc = std::allocator<T>;
#endif

template<typename T>
using Vector = std::vector<T, Alloc<T>>;
using ByteVector = Vector<uint8_t>;
using String = std::basic_string<char, std::char_traits<char>, Alloc<char>>;
template<typename K, typename V, typename H = std::hash<K>, typename E = std::equal_to<K>>
using HashMap = std::unordered_map<K, V, H, E, Alloc<std::pair<const K, V>>>;

template<typename T, typename... Args>
inline std::shared_ptr<T> MakeShared(Args&&... args) {
  return std::allocate_shared<T>(Alloc<T> {}, std::forward<Args>(args)...);
}

inline constexpr uint32_t kFormatMagic = 0x4342464Du; // 'MFBC' little-endian
inline constexpr uint32_t kFormatVersion = 3;
inline constexpr uint32_t kMaxGuestSpan = 65536;
inline constexpr uint32_t kMaxCodeSize = 256u * 1024u;
inline constexpr uint32_t kMaxEntryPoints = 4096;
inline constexpr uint32_t kMaxCodePages = 256;
inline constexpr uint32_t kMaxRelocations = 4096;
inline constexpr size_t kDefaultModuleFileBytes = 16u * 1024u * 1024u;
inline constexpr size_t kMaxModuleFileBytes = 64u * 1024u * 1024u;
inline constexpr size_t kSaturatedMarginBytes = 256u * 1024u;
inline constexpr size_t kSaturatedModuleBytes = kDefaultModuleFileBytes - kSaturatedMarginBytes;
inline constexpr size_t kMaxStagedModuleBytes = 16u * 1024u * 1024u;
inline constexpr size_t kUrgentStagedModuleBytes = 12u * 1024u * 1024u;
inline constexpr uint64_t kFlushIntervalNs = 8000000000ULL;
inline constexpr uint64_t kUrgentFlushIntervalNs = 1500000000ULL;
inline constexpr uint64_t kSteadyFlushDelayNs = 10000000000ULL;
inline constexpr uint64_t kSteadyRetrySpacingNs = 2000000000ULL;
inline constexpr uint32_t kSteadyMinStagedBlocks = 64u;
inline constexpr uint32_t kMaxSteadyFlushesPerTick = 2u;

inline size_t ComputeModuleFileLimit(uint64_t ImageSize) {
  if (ImageSize == 0) {
    return kDefaultModuleFileBytes;
  }
  const size_t Target = static_cast<size_t>(std::min<uint64_t>(ImageSize / 3u, kMaxModuleFileBytes));
  return std::clamp<size_t>(Target, kDefaultModuleFileBytes, kMaxModuleFileBytes);
}

// Relocation kinds supported cleanly by relocatable ARM64 block snapshots.
enum class CompactRelocType : uint8_t {
  NamedSymbolLiteral = 0, // 8-byte literal via GetNamedSymbolLiteral(Symbol)
  GuestRIPLiteral = 1,    // 8-byte literal: FileStartVA + TargetRVA
  GuestRIPMove = 2,       // 4-instruction LoadConstant(DOPAD): FileStartVA + TargetRVA
  IosTebTsdLdrImm = 3,    // 64-bit unsigned-offset LDR: current process TEB TSD slot
  GuestBaseMove = 4,      // 4-instruction LoadConstant(DOPAD): current GuestBase
};

inline bool PatchArm64LdrUImm64Offset(uint8_t* Code, uint32_t CodeSize, uint32_t Offset, uint32_t NewByteOffset) {
  if (!Code || (Offset & 3u) != 0 || uint64_t(Offset) + 4u > CodeSize ||
      NewByteOffset == 0 || (NewByteOffset & 7u) != 0 || (NewByteOffset >> 3) > 0xFFFu) {
    return false;
  }
  uint32_t Insn;
  std::memcpy(&Insn, Code + Offset, sizeof(Insn));
  if ((Insn & 0xFFC00000u) != 0xF9400000u) {
    return false;
  }
  Insn = (Insn & ~0x003FFC00u) | ((NewByteOffset >> 3) << 10);
  std::memcpy(Code + Offset, &Insn, sizeof(Insn));
  return true;
}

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
  kBlockFlagCodeCompressed = 1u << 1,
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
  uint32_t StoredCodeSize;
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
  uint32_t TSCScale = 0;
};
static_assert(sizeof(ConfigFingerprint) == 64);
static_assert(std::has_unique_object_representations_v<ConfigFingerprint>);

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

  const uint64_t EndRVA = uint64_t(MinRVA) + SpanLen;
  auto It = std::lower_bound(Relocs->begin(), Relocs->end(), MinRVA,
                             [](const auto& R, uint32_t RVA) { return R.first < RVA; });
  if (It == Relocs->end() || It->first >= EndRVA) {
    return XXH3_64bits(GuestBytes, SpanLen);
  }
  uint8_t StackBuf[4096];
  ByteVector HeapBuf;
  uint8_t* BufPtr = StackBuf;
  if (SpanLen > sizeof(StackBuf)) {
    HeapBuf.resize(SpanLen);
    BufPtr = HeapBuf.data();
  }
  std::memcpy(BufPtr, GuestBytes, SpanLen);
  for (; It != Relocs->end() && It->first < EndRVA; ++It) {
    const uint32_t Off = It->first - MinRVA;
    const auto Kind = static_cast<uint32_t>(It->second);
    if (Kind == 0 && Off + 4 <= SpanLen) {
      uint32_t V;
      std::memcpy(&V, BufPtr + Off, sizeof(V));
      V -= static_cast<uint32_t>(FileStartVA);
      std::memcpy(BufPtr + Off, &V, sizeof(V));
    } else if (Kind == 1 && Off + 8 <= SpanLen) {
      uint64_t V;
      std::memcpy(&V, BufPtr + Off, sizeof(V));
      V -= FileStartVA;
      std::memcpy(BufPtr + Off, &V, sizeof(V));
    }
  }

  return XXH3_64bits(BufPtr, SpanLen);
}

// Fast, self-contained LZ4 block codec using stack hash state + fextl::FEXAlloc
// output storage so FEX threads never touch Wine's process heap.
inline bool Lz4CompressBlock(std::span<const uint8_t> Src, ByteVector& Dst) {
  Dst.clear();
  const size_t Len = Src.size();
  if (Len < 64u || Len > kMaxCodeSize) {
    return false;
  }

  constexpr size_t kMinMatch = 4u;
  constexpr size_t kLastLiterals = 5u;
  constexpr size_t kMfLimit = 12u;
  constexpr size_t kMaxDist = 65535u;
  constexpr uint32_t kHashBits = 12u;
  constexpr size_t kHashSize = size_t{1} << kHashBits;

  const uint8_t* Base = Src.data();
  const size_t MfLimit = Len - kMfLimit;
  const size_t MatchLimit = Len - kLastLiterals;
  uint32_t HashTable[kHashSize] {};

  auto Hash4 = [Base](size_t P) -> uint32_t {
    uint32_t V = 0;
    std::memcpy(&V, Base + P, 4u);
    return (V * 2654435761u) >> (32u - kHashBits);
  };
  auto EmitExtLen = [](ByteVector& Out, size_t ExtraLen) {
    while (ExtraLen >= 255u) {
      Out.push_back(255u);
      ExtraLen -= 255u;
    }
    Out.push_back(static_cast<uint8_t>(ExtraLen));
  };

  Dst.reserve(Len);
  size_t Anchor = 0;
  size_t Pos = 0;

  while (Pos <= MfLimit) {
    size_t NextPos = Pos;
    size_t Step = 1u;
    uint32_t SearchMatchNb = 1u << 6;
    size_t Ref = 0;
    bool Found = false;

    while (NextPos <= MfLimit) {
      Pos = NextPos;
      NextPos += Step;
      Step = (SearchMatchNb++) >> 6;
      const uint32_t H = Hash4(Pos);
      const uint32_t Slot = HashTable[H];
      HashTable[H] = static_cast<uint32_t>(Pos + 1u);
      if (Slot != 0u) {
        const size_t Cand = static_cast<size_t>(Slot - 1u);
        if (Cand < Pos && (Pos - Cand) <= kMaxDist) {
          uint32_t A = 0, B = 0;
          std::memcpy(&A, Base + Cand, 4u);
          std::memcpy(&B, Base + Pos, 4u);
          if (A == B) {
            Ref = Cand;
            Found = true;
            break;
          }
        }
      }
    }

    if (!Found) {
      break;
    }

    while (Pos > Anchor && Ref > 0u && Base[Pos - 1u] == Base[Ref - 1u]) {
      --Pos;
      --Ref;
    }

    const size_t LitLen = Pos - Anchor;
    size_t MatchLen = kMinMatch;
    while (Pos + MatchLen < MatchLimit && Base[Ref + MatchLen] == Base[Pos + MatchLen]) {
      ++MatchLen;
    }

    const size_t MCode = MatchLen - kMinMatch;
    const size_t LitExtraBytes = (LitLen >= 15u) ? (1u + (LitLen - 15u) / 255u) : 0u;
    const size_t MatchExtraBytes = (MCode >= 15u) ? (1u + (MCode - 15u) / 255u) : 0u;
    if (Dst.size() + 1u + LitExtraBytes + LitLen + 2u + MatchExtraBytes + kLastLiterals >= Len) {
      Dst.clear();
      return false;
    }

    const uint8_t TokLit = static_cast<uint8_t>(std::min<size_t>(LitLen, 15u));
    const uint8_t TokMatch = static_cast<uint8_t>(std::min<size_t>(MCode, 15u));
    Dst.push_back(static_cast<uint8_t>((TokLit << 4) | TokMatch));
    if (LitLen >= 15u) {
      EmitExtLen(Dst, LitLen - 15u);
    }
    if (LitLen > 0u) {
      Dst.insert(Dst.end(), Base + Anchor, Base + Anchor + LitLen);
    }

    const uint16_t Offset = static_cast<uint16_t>(Pos - Ref);
    Dst.push_back(static_cast<uint8_t>(Offset & 0xFFu));
    Dst.push_back(static_cast<uint8_t>((Offset >> 8) & 0xFFu));
    if (MCode >= 15u) {
      EmitExtLen(Dst, MCode - 15u);
    }

    Pos += MatchLen;
    Anchor = Pos;
    if (Pos >= 2u && (Pos - 2u) <= MfLimit) {
      HashTable[Hash4(Pos - 2u)] = static_cast<uint32_t>(Pos - 1u);
    }
  }

  const size_t LastLit = Len - Anchor;
  const size_t LastExtraBytes = (LastLit >= 15u) ? (1u + (LastLit - 15u) / 255u) : 0u;
  if (Dst.size() + 1u + LastExtraBytes + LastLit >= Len) {
    Dst.clear();
    return false;
  }

  Dst.push_back(static_cast<uint8_t>(std::min<size_t>(LastLit, 15u) << 4));
  if (LastLit >= 15u) {
    EmitExtLen(Dst, LastLit - 15u);
  }
  if (LastLit > 0u) {
    Dst.insert(Dst.end(), Base + Anchor, Base + Anchor + LastLit);
  }

  return !Dst.empty() && Dst.size() < Len;
}

inline bool Lz4DecompressBlock(std::span<const uint8_t> Src, std::span<uint8_t> Dst) {
  if (Src.empty() || Dst.empty() || Dst.size() > kMaxCodeSize) {
    return false;
  }

  size_t InPos = 0;
  size_t OutPos = 0;
  const size_t InSize = Src.size();
  const size_t OutSize = Dst.size();

  while (InPos < InSize) {
    const uint8_t Tok = Src[InPos++];
    size_t LitLen = static_cast<size_t>(Tok >> 4);
    if (LitLen == 15u) {
      while (true) {
        if (InPos >= InSize) {
          return false;
        }
        const uint8_t B = Src[InPos++];
        if (LitLen > kMaxCodeSize) {
          return false;
        }
        LitLen += B;
        if (B != 255u) {
          break;
        }
      }
    }

    if (LitLen > InSize - InPos || LitLen > OutSize - OutPos) {
      return false;
    }
    if (LitLen > 0u) {
      std::memcpy(Dst.data() + OutPos, Src.data() + InPos, LitLen);
      InPos += LitLen;
      OutPos += LitLen;
    }

    if (InPos == InSize) {
      return (Tok & 0x0Fu) == 0u && OutPos == OutSize;
    }

    if (InSize - InPos < 2u) {
      return false;
    }
    const uint16_t Offset = static_cast<uint16_t>(Src[InPos]) | (static_cast<uint16_t>(Src[InPos + 1u]) << 8);
    InPos += 2u;
    if (Offset == 0u || Offset > OutPos) {
      return false;
    }

    size_t MatchLen = 4u + static_cast<size_t>(Tok & 0x0Fu);
    if ((Tok & 0x0Fu) == 15u) {
      while (true) {
        if (InPos >= InSize) {
          return false;
        }
        const uint8_t B = Src[InPos++];
        if (MatchLen > kMaxCodeSize) {
          return false;
        }
        MatchLen += B;
        if (B != 255u) {
          break;
        }
      }
    }

    if (MatchLen > OutSize - OutPos) {
      return false;
    }
    uint8_t* OutPtr = Dst.data() + OutPos;
    const uint8_t* MatchPtr = OutPtr - Offset;
    for (size_t i = 0; i < MatchLen; ++i) {
      OutPtr[i] = MatchPtr[i];
    }
    OutPos += MatchLen;
  }

  return InPos == InSize && OutPos == OutSize;
}

struct StagedBlock {
  BlockRecordHeader Header {};
  Vector<BlockEntryOffset> EntryPoints;
  Vector<uint32_t> CodePageRVAs;
  Vector<CompactReloc> Relocations;
  ByteVector CodeBytes;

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
  ByteVector RawBytes;
  uint64_t FileId = 0;
  uint64_t ConfigHash = 0;
  struct BlockIndex {
    uint32_t GuestEntryRVA;
    uint32_t RecordOffset;
  };
  static_assert(sizeof(BlockIndex) == 8);
  Vector<BlockIndex> Blocks;

  // Only called for records validated on input or produced by our serializer.
  ParsedBlockView ViewAt(const BlockIndex& Index) const {
    ParsedBlockView View {};
    const uint8_t* Cur = RawBytes.data() + Index.RecordOffset;
    std::memcpy(&View.Header, Cur, sizeof(View.Header));
    Cur += sizeof(View.Header);
    View.EntryPoints = {reinterpret_cast<const BlockEntryOffset*>(Cur), View.Header.NumEntryPoints};
    Cur += View.EntryPoints.size_bytes();
    View.Relocations = {reinterpret_cast<const CompactReloc*>(Cur), View.Header.NumRelocations};
    Cur += View.Relocations.size_bytes();
    View.CodePageRVAs = {reinterpret_cast<const uint32_t*>(Cur), View.Header.NumCodePages};
    Cur += View.CodePageRVAs.size_bytes();
    View.CodeBytes = {Cur, View.Header.StoredCodeSize};
    return View;
  }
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
  OutBlock.Header.StoredCodeSize = CodeSize;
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
    //   4 = RELOC_IOS_TEB_TSD_LDR
    //   5 = RELOC_GUEST_BASE_MOVE
    if (R.RawType == 0) {
      if ((R.Offset & 3u) != 0 || uint64_t(R.Offset) + 8u > CodeSize) return false;
      Cr.Type = static_cast<uint8_t>(CompactRelocType::NamedSymbolLiteral);
    } else if (R.RawType == 2) {
      if ((R.Offset & 3u) != 0 || uint64_t(R.Offset) + 8u > CodeSize || R.GuestRIPOrRVA >= ModuleSize) return false;
      Cr.Type = static_cast<uint8_t>(CompactRelocType::GuestRIPLiteral);
      Cr.TargetRVA = R.GuestRIPOrRVA;
    } else if (R.RawType == 3) {
      if ((R.Offset & 3u) != 0 || uint64_t(R.Offset) + 16u > CodeSize || R.GuestRIPOrRVA >= ModuleSize) return false;
      Cr.Type = static_cast<uint8_t>(CompactRelocType::GuestRIPMove);
      Cr.TargetRVA = R.GuestRIPOrRVA;
    } else if (R.RawType == 4 || R.RawType == 5) {
      const uint32_t Width = R.RawType == 4 ? 4u : 16u;
      if ((R.Offset & 3u) != 0 || uint64_t(R.Offset) + Width > CodeSize) return false;
      Cr.Type = static_cast<uint8_t>(R.RawType == 4 ? CompactRelocType::IosTebTsdLdrImm : CompactRelocType::GuestBaseMove);
      Cr.RegIdx = 0;
    } else {
      return false;
    }
    OutBlock.Relocations.push_back(Cr);
  }

  ByteVector Compressed;
  if (CodeSize >= 64u && Lz4CompressBlock(CodeBytes, Compressed) && Compressed.size() < CodeSize) {
    OutBlock.Header.BlockFlags |= kBlockFlagCodeCompressed;
    OutBlock.Header.StoredCodeSize = static_cast<uint32_t>(Compressed.size());
    OutBlock.CodeBytes = std::move(Compressed);
  } else {
    OutBlock.Header.StoredCodeSize = CodeSize;
    OutBlock.CodeBytes.assign(CodeBytes.begin(), CodeBytes.end());
  }
  return true;
}

inline bool ValidateParsedBlockBounds(const BlockRecordHeader& H,
                                      std::span<const BlockEntryOffset> EntryPoints,
                                      std::span<const CompactReloc> Relocs) {
  constexpr uint32_t AllowedFlags = kBlockFlagMonoHacks | kBlockFlagCodeCompressed;
  if ((H.BlockFlags & ~AllowedFlags) != 0u) {
    return false;
  }
  if (H.GuestSpanLen == 0 || H.GuestSpanLen > kMaxGuestSpan ||
      H.CodeSize == 0 || H.CodeSize > kMaxCodeSize ||
      H.StoredCodeSize == 0 || H.StoredCodeSize > kMaxCodeSize ||
      H.BlockBeginDelta > H.CodeSize || H.CodeOnlySize > H.CodeSize - H.BlockBeginDelta ||
      H.GuestBytesHash == 0 || H.NumEntryPoints == 0 || H.NumCodePages == 0) {
    return false;
  }
  if ((H.BlockFlags & kBlockFlagCodeCompressed) != 0u) {
    if (H.StoredCodeSize >= H.CodeSize) {
      return false;
    }
  } else if (H.StoredCodeSize != H.CodeSize) {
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
      if (uint64_t(R.Offset) + 8u > H.CodeSize) return false;
    } else if (R.Type == static_cast<uint8_t>(CompactRelocType::GuestRIPMove)) {
      if (uint64_t(R.Offset) + 16u > H.CodeSize) return false;
    } else if (R.Type == static_cast<uint8_t>(CompactRelocType::IosTebTsdLdrImm) ||
               R.Type == static_cast<uint8_t>(CompactRelocType::GuestBaseMove)) {
      const uint32_t Width = R.Type == static_cast<uint8_t>(CompactRelocType::IosTebTsdLdrImm) ? 4u : 16u;
      if (R.RegIdx != 0 || R.TargetRVA != 0 || uint64_t(R.Offset) + Width > H.CodeSize) return false;
    } else {
      return false;
    }
  }
  return true;
}

inline bool ParseModuleFile(ByteVector&& RawBytes,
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
  if (Hdr.NumBlocks > Hdr.PayloadSize / sizeof(BlockRecordHeader)) {
    Out = {};
    return false;
  }
  Out.Blocks.reserve(Hdr.NumBlocks);

  const uint8_t* Cur = Out.RawBytes.data() + sizeof(FileHeader);
  const uint8_t* End = Out.RawBytes.data() + Out.RawBytes.size();

  for (uint32_t i = 0; i < Hdr.NumBlocks; ++i) {
    if (static_cast<size_t>(End - Cur) < sizeof(BlockRecordHeader)) {
      Out = {};
      return false;
    }
    const uint32_t RecordOffset = static_cast<uint32_t>(Cur - Out.RawBytes.data());
    ParsedBlockView View {};
    std::memcpy(&View.Header, Cur, sizeof(BlockRecordHeader));
    Cur += sizeof(BlockRecordHeader);

    if (View.Header.NumEntryPoints > kMaxEntryPoints ||
        View.Header.NumCodePages > kMaxCodePages ||
        View.Header.NumRelocations > kMaxRelocations ||
        View.Header.CodeSize == 0 || View.Header.CodeSize > kMaxCodeSize ||
        View.Header.StoredCodeSize == 0 || View.Header.StoredCodeSize > kMaxCodeSize) {
      Out = {};
      return false;
    }

    const size_t EpBytes = static_cast<size_t>(View.Header.NumEntryPoints) * sizeof(BlockEntryOffset);
    const size_t CpBytes = static_cast<size_t>(View.Header.NumCodePages) * sizeof(uint32_t);
    const size_t RelocBytes = static_cast<size_t>(View.Header.NumRelocations) * sizeof(CompactReloc);
    const size_t CodeLen = View.Header.StoredCodeSize;
    const size_t Need = EpBytes + CpBytes + RelocBytes + CodeLen;
    if (Need > static_cast<size_t>(End - Cur)) {
      Out = {};
      return false;
    }

    // Record layout preserves natural alignment for every span without copies:
    //   FileHeader (48) -> BlockRecordHeader (56) -> BlockEntryOffset (8*N) ->
    //   CompactReloc (16*N) -> uint32_t CodePageRVAs (4*N) -> uint8_t CodeBytes -> PadTo8.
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
    if (!Out.Blocks.empty() && Out.Blocks.back().GuestEntryRVA >= View.Header.GuestEntryRVA) {
      Out = {};
      return false;
    }
    Out.Blocks.push_back({View.Header.GuestEntryRVA, RecordOffset});
  }

  if (Cur != End) { Out = {}; return false; }
  return true;
}

template<typename EmitFn>
inline void AppendMergedRecord(ByteVector& Buf, EmitFn&& Fn) {
  const size_t Before = Buf.size();
  Fn(Buf);
  const size_t RecLen = Buf.size() - Before;
  const size_t Pad = (8u - (RecLen & 7u)) & 7u;
  if (Pad) {
    Buf.resize(Buf.size() + Pad, 0);
  }
}

inline void SerializeParsedView(ByteVector& Buf, const ParsedBlockView& B) {
  AppendMergedRecord(Buf, [&](ByteVector& Out) {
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

inline void SerializeStagedBlock(ByteVector& Buf, const StagedBlock& B) {
  AppendMergedRecord(Buf, [&](ByteVector& Out) {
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
                                const Vector<StagedBlock>& Staged,
                                ByteVector& OutBytes,
                                Vector<LoadedModuleFile::BlockIndex>* OutIndex = nullptr,
                                size_t MaxFileBytes = kDefaultModuleFileBytes) {
  // Deduplicate by GuestEntryRVA with priority: Staged > MemFile > DiskFile,
  // emitting in deterministic sorted order while honoring MaxFileBytes.
  const size_t Limit = std::min<size_t>(MaxFileBytes, kMaxModuleFileBytes);
  enum class SourceKind : uint8_t { Disk = 0, Mem = 1, Stage = 2 };
  struct EntryRef {
    uint32_t RVA;
    SourceKind Kind;
    const LoadedModuleFile* File = nullptr;
    const LoadedModuleFile::BlockIndex* Index = nullptr;
    const StagedBlock* Stg = nullptr;
    size_t Size() const { return Stg ? Stg->SerializedSize() : File->ViewAt(*Index).SerializedSize(); }
  };
  Vector<EntryRef> Sorted;
  Sorted.reserve((DiskFile ? DiskFile->Blocks.size() : 0) + (MemFile ? MemFile->Blocks.size() : 0) + Staged.size());
  if (DiskFile) {
    for (const auto& Index : DiskFile->Blocks) {
      Sorted.push_back({Index.GuestEntryRVA, SourceKind::Disk, DiskFile, &Index, nullptr});
    }
  }
  if (MemFile) {
    for (const auto& Index : MemFile->Blocks) {
      Sorted.push_back({Index.GuestEntryRVA, SourceKind::Mem, MemFile, &Index, nullptr});
    }
  }
  for (const auto& Sb : Staged) {
    Sorted.push_back({Sb.Header.GuestEntryRVA, SourceKind::Stage, nullptr, nullptr, &Sb});
  }
  if (Sorted.empty()) return false;
  std::sort(Sorted.begin(), Sorted.end(), [](const EntryRef& A, const EntryRef& B) {
    return A.RVA != B.RVA ? A.RVA < B.RVA : A.Kind > B.Kind;
  });
  Sorted.erase(std::unique(Sorted.begin(), Sorted.end(), [](const EntryRef& A, const EntryRef& B) {
    return A.RVA == B.RVA;
  }), Sorted.end());

  size_t TargetSize = sizeof(FileHeader);
  size_t TargetCount = 0;
  for (const auto& Ref : Sorted) {
    const size_t Padded = (Ref.Size() + 7u) & ~size_t(7u);
    if (TargetSize + Padded > Limit) break;
    TargetSize += Padded;
    ++TargetCount;
  }
  if (OutIndex) {
    OutIndex->clear();
    OutIndex->reserve(TargetCount);
  }
  OutBytes.clear();
  OutBytes.reserve(TargetSize);
  OutBytes.resize(sizeof(FileHeader), 0);

  uint32_t WrittenBlocks = 0;
  for (const auto& Ref : Sorted) {
    const size_t RawRec = Ref.Size();
    const size_t PaddedRec = (RawRec + 7u) & ~size_t(7u);
    if (OutBytes.size() + PaddedRec > Limit) {
      break;
    }
    if (OutIndex) OutIndex->push_back({Ref.RVA, static_cast<uint32_t>(OutBytes.size())});
    if (Ref.Stg) {
      SerializeStagedBlock(OutBytes, *Ref.Stg);
    } else {
      SerializeParsedView(OutBytes, Ref.File->ViewAt(*Ref.Index));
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

using BeginInternalIOFn = uintptr_t (*)();
using EndInternalIOFn = void (*)(uintptr_t);

// Abstract host file-I/O hooks supplied by Windows `ImageTracker` (pure NT API)
// or host test harnesses so FEXCore remains 100% free of Win32 header includes.
struct PlatformIOHooks {
  bool (*ReadFile)(std::string_view Path, ByteVector& OutBytes) = nullptr;
  bool (*AtomicWriteFile)(std::string_view Dir, std::string_view FileName, std::span<const uint8_t> Data) = nullptr;
  String (*ResolveCacheDir)() = nullptr;
  uint64_t (*MonotonicTimeNs)() = nullptr;
  void (*LogLine)(bool Error, std::string_view Msg) = nullptr;
  bool (*ReadHeader)(std::string_view Path, FileHeader& Header) = nullptr;
  uintptr_t (*TryLockFile)(std::string_view Dir, std::string_view Name) = nullptr;
  void (*UnlockFile)(uintptr_t Token) = nullptr;
};

struct ModuleCacheEntry {
  uint64_t FileId = 0;
  uint64_t ConfigHash = 0;
  String ModuleName;
  String CacheDir;
  String CacheFileName;

  mutable std::shared_mutex LoadedMutex;
  std::shared_ptr<const LoadedModuleFile> LoadedData;

  std::mutex StageMutex;
  Vector<StagedBlock> StagedBlocks;
  HashMap<uint32_t, size_t> StagedIndex;
  size_t StagedBytes = 0;
  std::atomic<uint32_t> StagedCount {0};
  std::atomic<uint32_t> NextFlushThreshold {2048};
  std::atomic<uint64_t> LastFlushNs {0};
  std::atomic<bool> FlushDue {false};
  std::atomic<bool> StageHighWater {false};
  std::atomic<bool> Saturated {false};
  std::atomic<size_t> MaxFileBytes {kDefaultModuleFileBytes};

  std::mutex FlushMutex;

  std::atomic<uint64_t> Hits {0};
  std::atomic<uint64_t> Misses {0};
  std::atomic<uint64_t> HashRejects {0};
  std::atomic<uint64_t> Saved {0};
};

class ModuleCacheStore {
public:
  struct GlobalStats {
    uint64_t Hits = 0;
    uint64_t Misses = 0;
    uint64_t HashRejects = 0;
    uint64_t Saved = 0;
    uint64_t ModulesLoaded = 0;
    uint64_t BlocksLoaded = 0;
  };
  static ModuleCacheStore& Instance() {
    alignas(ModuleCacheStore) static unsigned char Storage[sizeof(ModuleCacheStore)];
    static ModuleCacheStore* Singleton = ::new (Storage) ModuleCacheStore();
    return *Singleton;
  }

  void SetInternalIOGuard(BeginInternalIOFn BeginFn, EndInternalIOFn EndFn) {
    std::scoped_lock lk(IOMutex);
    BeginInternalIO = BeginFn;
    EndInternalIO = EndFn;
  }

  void RegisterPlatformIO(const PlatformIOHooks& Hooks) {
    std::scoped_lock lk(IOMutex);
    IO = Hooks;
    if (IO.ResolveCacheDir) {
      ResolvedDir = IO.ResolveCacheDir();
    }
  }

  static String JoinDirFile(std::string_view Dir, std::string_view FileName) {
    String FullPath(Dir);
    if (!FullPath.empty() && FullPath.back() != '\\' && FullPath.back() != '/') {
      const bool UseSlash = FullPath.find('/') != std::string_view::npos && FullPath.find('\\') == std::string_view::npos;
      FullPath.push_back(UseSlash ? '/' : '\\');
    }
    FullPath.append(FileName);
    return FullPath;
  }

  static String BuildCacheFileName(std::string_view ModuleName, uint64_t FileId, uint64_t ConfigHash) {
    String Clean;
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
  void LoadModuleCache(uint64_t FileId, std::string_view ModuleName, uint64_t ConfigHash, uint64_t ImageSize = 0) {
    if (!Enabled() || !FileId || FileId == ~0ULL || !ConfigHash) {
      return;
    }

    PlatformIOHooks LocalIO;
    BeginInternalIOFn LocalBeginIO = nullptr;
    EndInternalIOFn LocalEndIO = nullptr;
    String Dir;
    {
      std::scoped_lock lk(IOMutex);
      LocalIO = IO;
      LocalBeginIO = BeginInternalIO;
      LocalEndIO = EndInternalIO;
      if (ResolvedDir.empty() && LocalIO.ResolveCacheDir) {
        ResolvedDir = LocalIO.ResolveCacheDir();
      }
      Dir = ResolvedDir;
    }

    if (Dir.empty()) {
      return;
    }

    const String FileName = BuildCacheFileName(ModuleName, FileId, ConfigHash);
    auto Entry = GetOrCreateEntry(FileId, ConfigHash, ModuleName, Dir, FileName, ImageSize);
    uint64_t InitialTime = 0;
    Entry->LastFlushNs.compare_exchange_strong(InitialTime, Now(), std::memory_order_relaxed);
    const size_t EntryMax = Entry->MaxFileBytes.load(std::memory_order_relaxed);
    const size_t SatBytes = EntryMax > kSaturatedMarginBytes ? (EntryMax - kSaturatedMarginBytes) : EntryMax;

    {
      std::shared_lock lk(Entry->LoadedMutex);
      if (Entry->LoadedData) {
        if (Entry->Saturated.load(std::memory_order_acquire) && Entry->LoadedData->RawBytes.size() < SatBytes) {
          Entry->Saturated.store(false, std::memory_order_release);
        }
        return;
      }
    }

    if (!LocalIO.ReadFile) {
      return;
    }

    ByteVector Bytes;
    const String FullPath = JoinDirFile(Dir, FileName);
    bool ReadOk = false;
    {
      ScopedInternalIO IOGuard(LocalBeginIO, LocalEndIO);
      ReadOk = LocalIO.ReadFile(FullPath, Bytes);
    }
    if (!ReadOk) {
      return;
    }

    auto Parsed = MakeShared<LoadedModuleFile>();
    if (!ParseModuleFile(std::move(Bytes), FileId, ConfigHash, *Parsed)) {
      char Msg[384];
      std::snprintf(Msg, sizeof(Msg), "corrupt/stale cache ignored: %.*s",
                    static_cast<int>(std::min<size_t>(FileName.size(), 256u)),
                    FileName.data());
      Log(LocalIO, true, std::string_view(Msg));
      return;
    }

    const size_t Count = Parsed->Blocks.size();
    const size_t FileKB = (Parsed->RawBytes.size() + 1023u) / 1024u;
    if (Parsed->RawBytes.size() >= SatBytes) {
      Entry->Saturated.store(true, std::memory_order_release);
    }
    {
      std::unique_lock lk(Entry->LoadedMutex);
      if (!Entry->LoadedData) {
        Entry->LoadedData = std::move(Parsed);
        GlobalModulesLoaded.fetch_add(1, std::memory_order_relaxed);
        GlobalBlocksLoaded.fetch_add(Count, std::memory_order_relaxed);
      }
    }
    char Msg[384];
    std::snprintf(Msg, sizeof(Msg), "loaded %.*s (%zu blocks, %zu KB)",
                  static_cast<int>(std::min<size_t>(ModuleName.size(), 192u)),
                  ModuleName.data(),
                  Count,
                  FileKB);
    Log(LocalIO, false, std::string_view(Msg));
  }

  struct LookupResult {
    std::shared_ptr<ModuleCacheEntry> Entry;
    std::shared_ptr<const LoadedModuleFile> File;
    std::optional<ParsedBlockView> Block;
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
      GlobalMisses.fetch_add(1, std::memory_order_relaxed);
      return {};
    }

    auto It = std::lower_bound(File->Blocks.begin(), File->Blocks.end(), GuestRVA,
                               [](const auto& Index, uint32_t RVA) { return Index.GuestEntryRVA < RVA; });
    if (It == File->Blocks.end() || It->GuestEntryRVA != GuestRVA) {
      Entry->Misses.fetch_add(1, std::memory_order_relaxed);
      GlobalMisses.fetch_add(1, std::memory_order_relaxed);
      return {};
    }

    const auto View = File->ViewAt(*It);
    return {std::move(Entry), std::move(File), View};
  }

  void RecordHit(const std::shared_ptr<ModuleCacheEntry>& Entry) {
    if (Entry) {
      Entry->Hits.fetch_add(1, std::memory_order_relaxed);
      const uint64_t TotalHits = GlobalHits.fetch_add(1, std::memory_order_relaxed) + 1u;
      const uint64_t LastRep = LastReportedHits.load(std::memory_order_relaxed);
      if (TotalHits == 256u || (TotalHits >= LastRep && (TotalHits - LastRep) >= 2048u)) {
        StatsLogDue.store(true, std::memory_order_release);
      }
    }
  }

  void RecordHit(uint64_t FileId, uint64_t ConfigHash) {
    RecordHit(FindEntry(FileId, ConfigHash));
  }

  void RecordHashReject(const std::shared_ptr<ModuleCacheEntry>& Entry) {
    if (Entry) {
      Entry->HashRejects.fetch_add(1, std::memory_order_relaxed);
      GlobalHashRejects.fetch_add(1, std::memory_order_relaxed);
    }
  }

  void RecordHashReject(uint64_t FileId, uint64_t ConfigHash) {
    RecordHashReject(FindEntry(FileId, ConfigHash));
  }

  GlobalStats GetStats() const {
    return {
      .Hits = GlobalHits.load(std::memory_order_relaxed),
      .Misses = GlobalMisses.load(std::memory_order_relaxed),
      .HashRejects = GlobalHashRejects.load(std::memory_order_relaxed),
      .Saved = GlobalSaved.load(std::memory_order_relaxed),
      .ModulesLoaded = GlobalModulesLoaded.load(std::memory_order_relaxed),
      .BlocksLoaded = GlobalBlocksLoaded.load(std::memory_order_relaxed),
    };
  }

  void StageBlock(uint64_t FileId, uint64_t ConfigHash, StagedBlock&& Block) {
    auto Entry = FindEntry(FileId, ConfigHash);
    if (!Entry || Entry->Saturated.load(std::memory_order_relaxed)) {
      return;
    }

    const size_t AddBytes = Block.SerializedSize();
    {
      std::scoped_lock lk(Entry->StageMutex);
      if (Entry->Saturated.load(std::memory_order_relaxed)) {
        return;
      }
      if (Entry->StagedBytes + AddBytes > kMaxStagedModuleBytes) {
        Entry->StageHighWater.store(true, std::memory_order_release);
        Entry->FlushDue.store(true, std::memory_order_release);
        AnyDue.store(true, std::memory_order_release);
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
      const uint32_t StagedSz = static_cast<uint32_t>(Entry->StagedBlocks.size());
      Entry->StagedCount.store(StagedSz, std::memory_order_release);

      const uint64_t TotalSaved = Entry->Saved.fetch_add(1, std::memory_order_relaxed) + 1;
      GlobalSaved.fetch_add(1, std::memory_order_relaxed);
      const uint32_t Thresh = Entry->NextFlushThreshold.load(std::memory_order_relaxed);
      if (Entry->StagedBytes >= kUrgentStagedModuleBytes) {
        Entry->StageHighWater.store(true, std::memory_order_release);
        Entry->FlushDue.store(true, std::memory_order_release);
        AnyDue.store(true, std::memory_order_release);
      } else if (TotalSaved >= Thresh) {
        Entry->FlushDue.store(true, std::memory_order_release);
        AnyDue.store(true, std::memory_order_release);
      } else if (StagedSz >= kSteadyMinStagedBlocks) {
        SweepPending.store(true, std::memory_order_release);
      }
    }
  }

  bool HasFlushDue() const {
    return AnyDue.load(std::memory_order_acquire);
  }

  bool ShouldCheckFlush() const {
    return AnyDue.load(std::memory_order_acquire) ||
           SweepPending.load(std::memory_order_acquire) ||
           StatsLogDue.load(std::memory_order_acquire);
  }

  void FlushDueModules() {
    const bool HadDue = AnyDue.exchange(false, std::memory_order_acq_rel);
    const bool DoSweep = SweepPending.exchange(false, std::memory_order_acq_rel);
    if (!HadDue && !DoSweep) {
      MaybeLogStats(false);
      return;
    }

    const uint64_t NowNs = Now();
    std::optional<Vector<std::shared_ptr<ModuleCacheEntry>>> Snapshot;
    auto GetSnapshot = [&]() -> const Vector<std::shared_ptr<ModuleCacheEntry>>& {
      if (!Snapshot) {
        Snapshot = AllEntries();
      }
      return *Snapshot;
    };

    if (HadDue) {
      for (const auto& Entry : GetSnapshot()) {
        if (!Entry->FlushDue.load(std::memory_order_acquire)) {
          continue;
        }
        if (Entry->Saturated.load(std::memory_order_acquire)) {
          std::scoped_lock lk(Entry->StageMutex);
          Entry->StagedBlocks.clear();
          Entry->StagedIndex.clear();
          Entry->StagedBytes = 0;
          Entry->StagedCount.store(0, std::memory_order_release);
          Entry->FlushDue.store(false, std::memory_order_release);
          continue;
        }
        const uint64_t Prev = Entry->LastFlushNs.load(std::memory_order_relaxed);
        const uint64_t MinInterval =
          Entry->StageHighWater.load(std::memory_order_acquire) ? kUrgentFlushIntervalNs : kFlushIntervalNs;
        if (Prev != 0 && NowNs >= Prev && (NowNs - Prev) < MinInterval) {
          AnyDue.store(true, std::memory_order_release);
          continue;
        }
        FlushEntryImpl(Entry, false, NowNs);
      }
    }

    if (DoSweep && NowNs != 0) {
      uint64_t LastSweep = LastSweepNs.load(std::memory_order_relaxed);
      if (LastSweep == 0) {
        LastSweepNs.compare_exchange_strong(LastSweep, NowNs, std::memory_order_relaxed);
        SweepPending.store(true, std::memory_order_release);
      } else if (NowNs < LastSweep || (NowNs - LastSweep) < kSteadyFlushDelayNs) {
        SweepPending.store(true, std::memory_order_release);
      } else {
        uint32_t Flushed = 0;
        bool MoreRemain = false;
        for (const auto& Entry : GetSnapshot()) {
          if (Entry->Saturated.load(std::memory_order_acquire) ||
              Entry->FlushDue.load(std::memory_order_acquire)) {
            continue;
          }
          if (Entry->StagedCount.load(std::memory_order_acquire) < kSteadyMinStagedBlocks) {
            continue;
          }
          const uint64_t Prev = Entry->LastFlushNs.load(std::memory_order_relaxed);
          if (Prev != 0 && NowNs >= Prev && (NowNs - Prev) < kSteadyFlushDelayNs) {
            MoreRemain = true;
            continue;
          }
          if (Flushed >= kMaxSteadyFlushesPerTick) {
            MoreRemain = true;
            break;
          }
          FlushEntryImpl(Entry, false, NowNs);
          ++Flushed;
        }
        if (MoreRemain) {
          const uint64_t Backoff = (kSteadyFlushDelayNs > kSteadyRetrySpacingNs)
            ? (kSteadyFlushDelayNs - kSteadyRetrySpacingNs)
            : 0ULL;
          const uint64_t NextBase = (NowNs > Backoff) ? (NowNs - Backoff) : 1ULL;
          LastSweepNs.store(NextBase, std::memory_order_relaxed);
          SweepPending.store(true, std::memory_order_release);
        } else {
          LastSweepNs.store(NowNs, std::memory_order_relaxed);
        }
      }
    }

    MaybeLogStats(false);
  }

  void FlushModule(uint64_t FileId, uint64_t ConfigHash) {
    if (auto Entry = FindEntry(FileId, ConfigHash)) {
      FlushEntryImpl(Entry, true, Now());
    }
  }

  void FlushAllModules() {
    AnyDue.store(false, std::memory_order_release);
    SweepPending.store(false, std::memory_order_release);
    auto Snapshot = AllEntries();
    const uint64_t NowNs = Now();
    for (const auto& Entry : Snapshot) {
      FlushEntryImpl(Entry, true, NowNs);
    }
    MaybeLogStats(true);
  }

  void ReleaseAll() {
    // In-flight lookups/flushes own shared_ptr snapshots and remain valid.
    // Never clear ImageTracker: SectionInfo refers to its ExecutableFileInfo.
    decltype(Entries) Retired;
    {
      std::unique_lock lk(RegistryMutex);
      Retired.swap(Entries);
      AnyDue.store(false, std::memory_order_release);
      SweepPending.store(false, std::memory_order_release);
      StatsLogDue.store(false, std::memory_order_release);
      LastSweepNs.store(0, std::memory_order_relaxed);
      GlobalHits.store(0, std::memory_order_relaxed);
      GlobalMisses.store(0, std::memory_order_relaxed);
      GlobalHashRejects.store(0, std::memory_order_relaxed);
      GlobalSaved.store(0, std::memory_order_relaxed);
      GlobalModulesLoaded.store(0, std::memory_order_relaxed);
      GlobalBlocksLoaded.store(0, std::memory_order_relaxed);
      LastReportedHits.store(0, std::memory_order_relaxed);
    }
    for (const auto& [K, Entry] : Retired) {
      std::unique_lock flk(Entry->LoadedMutex);
      Entry->LoadedData.reset();
    }
  }

private:
  ModuleCacheStore() = default;

  struct ScopedInternalIO {
    EndInternalIOFn EndFn = nullptr;
    uintptr_t Token = 0;

    ScopedInternalIO(BeginInternalIOFn Begin, EndInternalIOFn End)
      : EndFn(End) {
      if (Begin) {
        Token = Begin();
      }
    }
    ~ScopedInternalIO() {
      if (EndFn) {
        EndFn(Token);
      }
    }
    ScopedInternalIO(const ScopedInternalIO&) = delete;
    ScopedInternalIO& operator=(const ScopedInternalIO&) = delete;
  };

  struct ScopedFileLock {
    const PlatformIOHooks& Hooks;
    BeginInternalIOFn Begin;
    EndInternalIOFn End;
    uintptr_t Token = 0;
    ~ScopedFileLock() {
      if (Token && Hooks.UnlockFile) {
        ScopedInternalIO Guard(Begin, End);
        Hooks.UnlockFile(Token);
      }
    }
  };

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
                                                     const String& Dir,
                                                     const String& FileName,
                                                     uint64_t ImageSize = 0) {
    const size_t Limit = ComputeModuleFileLimit(ImageSize);
    {
      std::shared_lock lk(RegistryMutex);
      auto It = Entries.find({FileId, ConfigHash});
      if (It != Entries.end()) {
        const size_t Cur = It->second->MaxFileBytes.load(std::memory_order_relaxed);
        if (Limit > Cur) {
          It->second->MaxFileBytes.store(Limit, std::memory_order_relaxed);
        }
        return It->second;
      }
    }
    std::unique_lock lk(RegistryMutex);
    auto& Slot = Entries[{FileId, ConfigHash}];
    if (!Slot) {
      Slot = MakeShared<ModuleCacheEntry>();
      Slot->FileId = FileId;
      Slot->ConfigHash = ConfigHash;
      Slot->ModuleName.assign(ModuleName);
      Slot->CacheDir = Dir;
      Slot->CacheFileName = FileName;
      Slot->MaxFileBytes.store(Limit, std::memory_order_relaxed);
    } else if (Limit > Slot->MaxFileBytes.load(std::memory_order_relaxed)) {
      Slot->MaxFileBytes.store(Limit, std::memory_order_relaxed);
    }
    return Slot;
  }

  Vector<std::shared_ptr<ModuleCacheEntry>> AllEntries() {
    std::shared_lock lk(RegistryMutex);
    Vector<std::shared_ptr<ModuleCacheEntry>> Out;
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

  static void Log(const PlatformIOHooks& LocalIO, bool Err, std::string_view Msg) {
    if (LocalIO.LogLine) {
      LocalIO.LogLine(Err, Msg);
    }
  }

  void FlushEntryImpl(const std::shared_ptr<ModuleCacheEntry>& Entry, bool Force, uint64_t NowNs) {
    PlatformIOHooks LocalIO;
    BeginInternalIOFn LocalBeginIO = nullptr;
    EndInternalIOFn LocalEndIO = nullptr;
    {
      std::scoped_lock lk(IOMutex);
      LocalIO = IO;
      LocalBeginIO = BeginInternalIO;
      LocalEndIO = EndInternalIO;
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

    if (Entry->Saturated.load(std::memory_order_acquire)) {
      std::scoped_lock lk(Entry->StageMutex);
      Entry->StagedBlocks.clear();
      Entry->StagedIndex.clear();
      Entry->StagedBytes = 0;
      Entry->StagedCount.store(0, std::memory_order_release);
      Entry->FlushDue.store(false, std::memory_order_release);
      return;
    }

    {
      std::scoped_lock lk(Entry->StageMutex);
      if (Entry->StagedBlocks.empty()) {
        Entry->StagedCount.store(0, std::memory_order_release);
        Entry->FlushDue.store(false, std::memory_order_release);
        return;
      }
    }

    // Serialize read/merge/rename across processes. A busy writer is retried
    // on a later dispatcher flush, without dropping our staged blocks.
    ScopedFileLock FileLock {LocalIO, LocalBeginIO, LocalEndIO};
    if (LocalIO.TryLockFile) {
      ScopedInternalIO IOGuard(LocalBeginIO, LocalEndIO);
      FileLock.Token = LocalIO.TryLockFile(Entry->CacheDir, Entry->CacheFileName);
      if (!FileLock.Token) {
        Entry->FlushDue.store(true, std::memory_order_release);
        AnyDue.store(true, std::memory_order_release);
        return;
      }
    }

    Vector<StagedBlock> ToFlush;
    {
      std::scoped_lock lk(Entry->StageMutex);
      if (Entry->StagedBlocks.empty()) {
        Entry->StagedCount.store(0, std::memory_order_release);
        Entry->FlushDue.store(false, std::memory_order_release);
        return;
      }
      ToFlush.swap(Entry->StagedBlocks);
      Entry->StagedIndex.clear();
      Entry->StagedBytes = 0;
      Entry->StagedCount.store(0, std::memory_order_release);
      Entry->FlushDue.store(false, std::memory_order_release);
      Entry->StageHighWater.store(false, std::memory_order_release);

      const uint64_t Saved = Entry->Saved.load(std::memory_order_relaxed);
      const uint32_t Next = static_cast<uint32_t>(std::min<uint64_t>(Saved + 4096, UINT32_MAX));
      Entry->NextFlushThreshold.store(Next, std::memory_order_relaxed);
      if (NowNs) Entry->LastFlushNs.store(NowNs, std::memory_order_relaxed);
    }

    auto RestoreStages = [&]() {
      std::scoped_lock lk(Entry->StageMutex);
      for (auto& Block : ToFlush) {
        const uint32_t RVA = Block.Header.GuestEntryRVA;
        const size_t Bytes = Block.SerializedSize();
        // A block compiled during I/O is newer and must win on retry.
        if (!Entry->StagedIndex.contains(RVA) && Entry->StagedBytes + Bytes <= kMaxStagedModuleBytes) {
          Entry->StagedIndex.emplace(RVA, Entry->StagedBlocks.size());
          Entry->StagedBlocks.push_back(std::move(Block));
          Entry->StagedBytes += Bytes;
        }
      }
      Entry->StagedCount.store(static_cast<uint32_t>(Entry->StagedBlocks.size()), std::memory_order_release);
      if (Entry->StagedBytes >= kUrgentStagedModuleBytes) {
        Entry->StageHighWater.store(true, std::memory_order_release);
      }
      Entry->FlushDue.store(true, std::memory_order_release);
      AnyDue.store(true, std::memory_order_release);
    };

    std::shared_ptr<const LoadedModuleFile> MemFile;
    {
      std::shared_lock lk(Entry->LoadedMutex);
      MemFile = Entry->LoadedData;
    }

    // Re-read current disk cache outside all FEX locks so concurrent processes
    // sharing DLLs (e.g. multiple steamwebhelper.exe CEF processes) merge cleanly.
    LoadedModuleFile ParsedDisk;
    bool HasDiskFile = false;
    if (LocalIO.ReadFile && !Entry->CacheDir.empty()) {
      const String FullPath = JoinDirFile(Entry->CacheDir, Entry->CacheFileName);
      // Atomic snapshots carry their payload fingerprint in the 48-byte
      // header. Reuse validated memory when that header is unchanged.
      FileHeader DiskHeader {};
      bool Unchanged = false;
      if (MemFile && LocalIO.ReadHeader) {
        ScopedInternalIO IOGuard(LocalBeginIO, LocalEndIO);
        Unchanged = LocalIO.ReadHeader(FullPath, DiskHeader) &&
                    std::memcmp(&DiskHeader, MemFile->RawBytes.data(), sizeof(DiskHeader)) == 0;
      }
      ByteVector DiskBytes;
      bool ReadOk = false;
      if (!Unchanged) {
        ScopedInternalIO IOGuard(LocalBeginIO, LocalEndIO);
        ReadOk = LocalIO.ReadFile(FullPath, DiskBytes);
      }
      if (ReadOk && ParseModuleFile(std::move(DiskBytes), Entry->FileId, Entry->ConfigHash, ParsedDisk)) {
        HasDiskFile = true;
      }
    }

    const size_t EntryMax = Entry->MaxFileBytes.load(std::memory_order_relaxed);
    const size_t SatBytes = EntryMax > kSaturatedMarginBytes ? (EntryMax - kSaturatedMarginBytes) : EntryMax;

    auto NewMem = MakeShared<LoadedModuleFile>();
    auto& OutBytes = NewMem->RawBytes;
    if (!SerializeModuleFile(Entry->FileId, Entry->ConfigHash, HasDiskFile ? &ParsedDisk : nullptr, MemFile.get(), ToFlush, OutBytes, &NewMem->Blocks, EntryMax)) {
      RestoreStages();
      return;
    }

    bool WriteOk = false;
    {
      ScopedInternalIO IOGuard(LocalBeginIO, LocalEndIO);
      WriteOk = LocalIO.AtomicWriteFile(Entry->CacheDir, Entry->CacheFileName, OutBytes);
    }
    if (!WriteOk) {
      RestoreStages();
      char Msg[384];
      std::snprintf(Msg, sizeof(Msg), "flush failed: %.*s",
                    static_cast<int>(std::min<size_t>(Entry->CacheFileName.size(), 256u)),
                    Entry->CacheFileName.data());
      Log(LocalIO, true, std::string_view(Msg));
      return;
    }

    const size_t OutSize = OutBytes.size();
    const size_t OutKB = (OutSize + 1023u) / 1024u;
    if (OutSize >= SatBytes) {
      Entry->Saturated.store(true, std::memory_order_release);
    }

    // The serializer built the compact index while writing records. No second
    // parse or payload checksum is needed for our own validated output.
    NewMem->FileId = Entry->FileId;
    NewMem->ConfigHash = Entry->ConfigHash;
    {
      const size_t TotalBlocks = NewMem->Blocks.size();
      {
        std::unique_lock lk(Entry->LoadedMutex);
        Entry->LoadedData = std::move(NewMem);
      }
      char Msg[384];
      std::snprintf(Msg, sizeof(Msg),
                    "flushed %.*s: +%zu staged, total=%zu blocks (%zu KB, cap=%zu MB, hits=%llu, hash_reject=%llu)",
                    static_cast<int>(std::min<size_t>(Entry->ModuleName.size(), 160u)),
                    Entry->ModuleName.data(),
                    ToFlush.size(),
                    TotalBlocks,
                    OutKB,
                    EntryMax >> 20u,
                    static_cast<unsigned long long>(Entry->Hits.load(std::memory_order_relaxed)),
                    static_cast<unsigned long long>(Entry->HashRejects.load(std::memory_order_relaxed)));
      Log(LocalIO, false, std::string_view(Msg));
    }
  }

  void MaybeLogStats(bool Force) {
    const bool Due = StatsLogDue.exchange(false, std::memory_order_acq_rel);
    if (!Force && !Due) {
      return;
    }
    const GlobalStats S = GetStats();
    if (Force && S.Hits == 0u && S.Saved == 0u && S.ModulesLoaded == 0u) {
      return;
    }
    LastReportedHits.store(S.Hits, std::memory_order_relaxed);
    PlatformIOHooks LocalIO;
    {
      std::scoped_lock lk(IOMutex);
      LocalIO = IO;
    }
    char Msg[256];
    std::snprintf(Msg, sizeof(Msg),
                  "stats: hits=%llu misses=%llu hash_reject=%llu saved=%llu loaded_mods=%llu loaded_blocks=%llu",
                  static_cast<unsigned long long>(S.Hits),
                  static_cast<unsigned long long>(S.Misses),
                  static_cast<unsigned long long>(S.HashRejects),
                  static_cast<unsigned long long>(S.Saved),
                  static_cast<unsigned long long>(S.ModulesLoaded),
                  static_cast<unsigned long long>(S.BlocksLoaded));
    Log(LocalIO, false, std::string_view(Msg));
  }

  mutable std::shared_mutex RegistryMutex;
  HashMap<CacheKey, std::shared_ptr<ModuleCacheEntry>, CacheKeyHash> Entries;
  std::mutex IOMutex;
  PlatformIOHooks IO {};
  BeginInternalIOFn BeginInternalIO = nullptr;
  EndInternalIOFn EndInternalIO = nullptr;
  String ResolvedDir;
  std::atomic<bool> AnyDue {false};
  std::atomic<bool> SweepPending {false};
  std::atomic<bool> StatsLogDue {false};
  std::atomic<uint64_t> LastSweepNs {0};
  std::atomic<uint64_t> GlobalHits {0};
  std::atomic<uint64_t> GlobalMisses {0};
  std::atomic<uint64_t> GlobalHashRejects {0};
  std::atomic<uint64_t> GlobalSaved {0};
  std::atomic<uint64_t> GlobalModulesLoaded {0};
  std::atomic<uint64_t> GlobalBlocksLoaded {0};
  std::atomic<uint64_t> LastReportedHits {0};
};

} // namespace FEXCore::PersistentBlockCache
