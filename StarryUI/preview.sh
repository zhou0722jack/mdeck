#!/bin/bash
set -euo pipefail
xcrun simctl list devices available
device() {
  xcrun simctl list -j devices available | python3 -c '
import json, sys
pool = json.load(sys.stdin)["devices"]
print(next((d["udid"] for k in reversed(sorted(pool)) if "iOS-" in k
            for d in pool[k] if d["name"].startswith(sys.argv[1])), ""))
' "$1"
}
phone=$(device iPhone)
pad=$(device iPad)
[[ -n "$phone$pad" ]] || exit 0
bash StarryUI/package.sh simulator
for kind in phone pad; do
  id=${!kind}
  [[ -n "$id" ]] || continue
  xcrun simctl bootstatus "$id" -b
  xcrun simctl install "$id" "$(cat dist/sim-path)"
  xcrun simctl launch "$id" com.mdeck.starryui
  sleep 6
  xcrun simctl io "$id" screenshot "dist/$kind.png"
  echo ready=yes >> "$GITHUB_OUTPUT"
  xcrun simctl shutdown "$id"
done
