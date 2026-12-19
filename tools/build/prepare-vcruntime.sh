#!/usr/bin/env bash
set -euo pipefail
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
DEST="$ROOT/app/Madeira/x86_64-vcruntime"
CACHE="$ROOT/toolchains/downloads"
EXE="${VC_REDIST_X64:-$CACHE/vc_redist.x64.exe}"
URL="https://aka.ms/vc14/vc_redist.x64.exe"
CHECK="$(dirname "${BASH_SOURCE[0]}")/vcruntime.py"
if python3 "$CHECK" "$DEST" >/dev/null 2>&1; then
  echo "Visual C++ runtime: cached"
  exit 0
fi

command -v 7zz >/dev/null || { echo "ERROR: 7zz is required (brew install sevenzip)" >&2; exit 1; }
mkdir -p "$DEST" "$CACHE"

if [[ ! -f "$EXE" ]]; then
  echo "Downloading the official Microsoft Visual C++ x64 Redistributable..."
  curl -fL "$URL" -o "$EXE"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/redist"

# 7-Zip 26 normally exposes only the Burn UX. Locate every intact embedded
# cabinet, including the attached container that holds the MFC payload.
python3 - "$EXE" "$TMP/redist" <<'PYCAB'
import struct, sys
from pathlib import Path
installer = Path(sys.argv[1])
if not 0 < installer.stat().st_size <= 128 << 20:
    sys.exit("Unexpected redistributable size")
data = installer.read_bytes()
i = 0
carved = 0
while (i := data.find(b"MSCF\0\0\0\0", i)) >= 0:
    if i + 36 > len(data):
        break
    size = struct.unpack_from("<I", data, i + 8)[0]
    if size < 36 or i + size > len(data):
        i += 8
        continue
    carved += size
    if carved > 256 << 20:
        sys.exit("Unexpected cumulative cabinet size")
    Path(sys.argv[2], f"carved-{i:x}.cab").write_bytes(data[i:i + size])
    i += 8
PYCAB
# The attached container is itself a CAB whose members (a0, a1, ...) are the
# MSIs and payload CABs, with no file extensions.
for cab in "$TMP"/redist/carved-*.cab; do
  [[ -e "$cab" ]] && 7zz x -y "$cab" -o"$TMP/redist/${cab##*/}.d" >/dev/null || true
done

# The current Microsoft x64 package can also contain ARM64 payloads. Extract all
# CABs, then select only PE32+ AMD64 (Machine 0x8664) DLLs by reading each PE
# header. This keeps the build correct even if Microsoft changes CAB ordering.
CABS=()
while IFS= read -r cab; do CABS+=("$cab"); done < <(find "$TMP/redist" -type f -exec sh -c '[ "$(head -c 4 "$1")" = MSCF ]' _ {} \; -print | sort)
(( ${#CABS[@]} > 0 )) || { echo "ERROR: could not locate CAB payloads inside $EXE" >&2; exit 1; }

mkdir -p "$TMP/cabs"
for i in "${!CABS[@]}"; do
  mkdir -p "$TMP/cabs/$i"
  7zz x -y "${CABS[$i]}" -o"$TMP/cabs/$i" >/dev/null || true
done

python3 "$CHECK" "$DEST" --select-from "$TMP/cabs"
echo "Visual C++ runtime: extracted to $DEST"
