#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Sign the two embedded frameworks before the app, then verify them again
# alongside the outer signature in the local package/verification step.
set -euo pipefail
action="${1:?expected sign or verify}"
app="${2:?expected .app path}"
[[ "$action" == sign || "$action" == verify ]]
[[ "$app" == /*.app && -d "$app" && ! -L "$app" && ! -L "$app/Frameworks" ]]
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
if [[ "${CODE_SIGNING_ALLOWED:-}" == NO ]]; then identity=-; fi
for name in ObeliskCore DXMTNative; do
    framework="$app/Frameworks/$name.framework"
    [[ -d "$framework" && ! -L "$framework" && -f "$framework/$name" && ! -L "$framework/$name" ]]
    if [[ "$action" == sign ]]; then
        codesign --force --sign "$identity" --timestamp=none "$framework"
    fi
    codesign --verify --strict "$framework"
done
if [[ "$action" == verify ]]; then
    codesign --verify --strict "$app"
fi
