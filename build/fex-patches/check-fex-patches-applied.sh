#!/bin/bash
# check-fex-patches-applied.sh [REPO] [STEPS_DIR]   (pre-build check, next to fix-markers.sh)
# 1. every build/fex-patches/*.patch must be applied on the FEX tree (apply.sh --check, read only)
# 2. every step patch of the build brief that adds a build/fex-patches/*.patch must have that file present and applied
# 3. every pending-prs/*fex* folder that is queued (its name appears in the brief's steps.tsv, or it has a QUEUED file)
#    must have each of its .patch files reverse-apply on the FEX tree. Other folders are listed as "not queued".
# Prints PASS or FAIL (with the missing names). Exit 0 / 1. Changes nothing.
set -u
R="${1:-$HOME/Madeira}"
PP="${PENDING_PRS:-/mnt/c/Users/cam/Desktop/claudepot/pending-prs}"
S="${2:-}"
if [ -z "$S" ]; then S="$(ls -d "$HOME"/build-0.2.*/brief/build-0.2.*/ 2>/dev/null | sort -V | tail -1)"; fi
fail=0; missing=()
echo "check-fex-patches-applied: repo $R, FEX $(git -C "$R/FEX" rev-parse --short HEAD 2>/dev/null || echo unknown), brief ${S:-none}"
out="$(bash "$R/build/fex-patches/apply.sh" --check 2>&1)"; rc=$?
n=$(ls "$R"/build/fex-patches/*.patch 2>/dev/null | wc -l)
if [ $rc -ne 0 ]; then
    fail=1
    while IFS= read -r l; do missing+=("${l#fex-patches: }"); done < <(echo "$out" | grep 'NOT APPLIED' | sed 's/ NOT APPLIED//')
    echo "  1. FAIL: patches not applied: $(echo "$out" | grep 'NOT APPLIED' | sed 's/fex-patches: //; s/ NOT APPLIED//' | tr '\n' ' ')"
    echo "$out" | grep -v 'already applied\|NOT APPLIED\|warning:' | sed 's/^/     /'
else
    echo "  1. ok: all $n files in build/fex-patches are applied"
fi
if [ -n "$S" ] && [ -d "$S/patches" ]; then
    added="$(grep -h '^+++ b/build/fex-patches/.*\.patch' "$S"/patches/*.patch 2>/dev/null | sed 's#^+++ b/build/fex-patches/##' | sort -u)"
    c=0; bad=""
    for f in $added; do
        c=$((c + 1))
        if [ ! -f "$R/build/fex-patches/$f" ]; then bad="$bad $f(missing file)"
        elif echo "$out" | grep -q "$f NOT APPLIED"; then bad="$bad $f(not applied)"; fi
    done
    if [ -n "$bad" ]; then fail=1; echo "  2. FAIL: brief steps add patches that are not in place:$bad"
    else echo "  2. ok: $c FEX patch file(s) added by the brief's steps are present and applied"; fi
else echo "  2. skipped: no brief steps dir found"; fi
c=0; bad=""
for d in "$PP"/*fex*/; do
    [ -d "$d" ] || continue
    nm="$(basename "$d")"
    q=0
    [ -f "$d/QUEUED" ] && q=1
    [ -n "$S" ] && [ -f "$S/steps.tsv" ] && grep -q "$nm" "$S/steps.tsv" && q=1
    if [ $q = 0 ]; then echo "  3. not queued (info): $nm"; continue; fi
    for p in "$d"/*.patch; do
        [ -f "$p" ] || continue
        c=$((c + 1))
        git -C "$R/FEX" apply --reverse --check "$p" 2>/dev/null || git -C "$R" apply --reverse --check "$p" 2>/dev/null || bad="$bad $nm/$(basename "$p")"
    done
done
if [ -n "$bad" ]; then fail=1; echo "  3. FAIL: queued pending-prs FEX patches not applied on the tree:$bad"
else echo "  3. ok: $c queued pending-prs FEX patch(es) checked"; fi
if [ $fail = 0 ]; then echo "PASS: check-fex-patches-applied"; else echo "FAIL: check-fex-patches-applied"; fi
exit $fail
