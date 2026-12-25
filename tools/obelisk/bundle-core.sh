#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
app="${CODESIGNING_FOLDER_PATH:-${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}}"
case "$app" in /*.app) ;; *) echo 'Expected an absolute .app output' >&2; exit 1;; esac
[[ -d "$app" && ! -L "$app" && ! -L "$app/Frameworks" ]]
root="${MADEIRA_OBELISK_PAYLOAD:-}"
if [[ -n "$root" ]]; then
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
        echo "Private Obelisk resources are local only" >&2
        exit 1
    fi
    python3 "$(dirname "$0")/payload.py" --root "$root"
fi
for name in ObeliskCore DXMTNative; do
    dest="$app/Frameworks/$name.framework"
    rm -rf "$dest"
    [[ -n "$root" ]] || continue
    mkdir -p "$app/Frameworks"
    cp -R "$root/Frameworks/$name.framework" "$dest"
done
rm -rf "$app/obelisk-guestfiles"
if [[ -n "$root" ]]; then
    cp -R "$root/obelisk-guestfiles" "$app/"
    # Check the actual copies, including all guest paths and modes. Re-signing
    # changes the Mach-O bytes so the source locks must be checked first.
    python3 "$(dirname "$0")/payload.py" --embedded --root "$app"
    bash "$(dirname "$0")/sign-core.sh" sign "$app"
fi
