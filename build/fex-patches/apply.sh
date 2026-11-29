#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
#
# Applies Madeira's own FEX changes (build/fex-patches/*.patch, in order) to the
# FEX checkout before build/fex-arm64ec/build.sh and build/fex-wow64/build.sh
# build it. The FEX submodule and its repository are not changed: the patches
# only touch the working tree, and a patch already applied is skipped, so both
# build scripts can call this. `apply.sh --revert` takes them out again.
# These patches are Madeira's, not FEX-Emu's: see build/fex-patches/README.md.
set -eu
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
F="$R/FEX"
shopt -s nullglob
patches=("$R"/build/fex-patches/*.patch)
# Nothing to do without patches (and bash 3.2 under set -u rejects "${patches[@]}" when empty).
[ ${#patches[@]} -gt 0 ] || exit 0

stack_already_applied() (
    # A later patch can change an earlier patch's context. Check the complete
    # stack in reverse order on copies of its files before touching the checkout.
    scratch="$(mktemp -d)" || return 1
    trap 'rm -rf "$scratch"' EXIT
    files="$(git -C "$F" apply --numstat "${patches[@]}")" || return 1
    while IFS=$'\t' read -r added removed file; do
        if [ -f "$F/$file" ]; then
            mkdir -p "$scratch/$(dirname "$file")" || return 1
            cp "$F/$file" "$scratch/$file" || return 1
        fi
    done <<< "$files"
    for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
        git -C "$scratch" apply --reverse "${patches[$i]}" 2>/dev/null || return 1
    done
)

if [ "${1:-}" = --revert ]; then
    for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
        p="${patches[$i]}"
        if git -C "$F" apply --reverse --check "$p" 2>/dev/null; then
            git -C "$F" apply --reverse "$p"
            echo "fex-patches: reverted $(basename "$p")"
        fi
    done
    rm -f "$F/FEXCore/include/FEXCore/Utils/SteamProbe.h" "$F/FEXCore/include/FEXCore/Utils/steam_probe_abi.h"
    rm -f "$F/FEXCore/include/FEXCore/Utils/L1CacheIndex.h" "$F/FEXCore/include/FEXCore/Utils/L1CacheIndexEmitter.h"
    rm -f "$F/FEXCore/include/FEXCore/Utils/SteamCompileReason.h" "$F/FEXCore/include/FEXCore/Utils/steam_compile_reason_abi.h"
    rm -f "$F/FEXCore/include/FEXCore/Utils/DFEScratch.h" "$F/FEXCore/include/FEXCore/Utils/PreviousCode.h" "$F/FEXCore/include/FEXCore/Utils/DualCodeSegments.h"
    rm -f "$F/FEXCore/include/FEXCore/Utils/PersistentBlockCache.h"
    exit 0
fi
cp "$R/build/fex-patches/SteamProbe.h" "$R/build/fex-patches/steam_probe_abi.h" "$F/FEXCore/include/FEXCore/Utils/"
cp "$R/build/fex-patches/L1CacheIndex.h" "$R/build/fex-patches/L1CacheIndexEmitter.h" "$F/FEXCore/include/FEXCore/Utils/"
cp "$R/build/fex-patches/SteamCompileReason.h" "$R/build/fex-patches/steam_compile_reason_abi.h" "$F/FEXCore/include/FEXCore/Utils/"
cp "$R/build/fex-patches/DFEScratch.h" "$R/build/fex-patches/PreviousCode.h" "$R/build/fex-patches/DualCodeSegments.h" "$F/FEXCore/include/FEXCore/Utils/"
cp "$R/build/fex-patches/PersistentBlockCache.h" "$F/FEXCore/include/FEXCore/Utils/"
for p in "${patches[@]}"; do
    if git -C "$F" apply --reverse --check "$p" 2>/dev/null; then
        echo "fex-patches: $(basename "$p") already applied"
    elif git -C "$F" apply --check "$p" 2>/dev/null; then
        git -C "$F" apply "$p"
        echo "fex-patches: applied $(basename "$p")"
    elif stack_already_applied; then
        echo "fex-patches: complete patch stack already applied"
        exit 0
    else
        echo "fex-patches: $(basename "$p") does not apply on FEX $(git -C "$F" rev-parse --short HEAD)" >&2
        exit 1
    fi
done
