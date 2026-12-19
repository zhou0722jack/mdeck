#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
app="${CODESIGNING_FOLDER_PATH:-${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}}"
case "$app" in /*.app) ;; *) echo 'Expected an absolute .app output' >&2; exit 1;; esac
[[ -d "$app" && ! -L "$app" && ! -L "$app/Frameworks" ]]
root="${MADEIRA_OBELISK_PAYLOAD:-}"
if [[ -n "$root" ]]; then
    python3 "$(dirname "$0")/payload.py" --root "$root"
fi
for name in ObeliskCore DXMTNative; do
    dest="$app/Frameworks/$name.framework"
    rm -rf "$dest"
    [[ -n "$root" ]] || continue
    mkdir -p "$app/Frameworks"
    cp -R "$root/Frameworks/$name.framework" "$dest"
    # package-ipa.sh signs the enclosing app ad hoc when Xcode signing is disabled.
    identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
    if [[ "${CODE_SIGNING_ALLOWED:-}" == NO ]]; then identity=-; fi
    codesign --force --sign "$identity" --timestamp=none "$dest"
    codesign --verify --strict "$dest"
done
rm -rf "$app/obelisk-guestfiles"
if [[ -n "$root" ]]; then
    cp -R "$root/obelisk-guestfiles" "$app/"
fi
