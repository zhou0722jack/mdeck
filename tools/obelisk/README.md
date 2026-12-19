# Madeira 215 optional Wine Linux payload

The archived integration notes describe several older prototypes. For this branch, supply the unmodified private 215 public-id IPA to a trusted local or CI job. Keep the IPA and extracted directory outside caches, logs and published artifacts. The script accepts the pinned input only. It copies the two arm64 images and plists and the 957 guest files. It excludes provisioning, entitlements, CodeResources and unrelated frameworks. The original Mach-O bytes include embedded signatures until the nested signing phase replaces them.

```sh
python3 tools/obelisk/payload.py --ipa "$PRIVATE_IPA"
python3 tools/obelisk/payload.py
MADEIRA_TEST_IPA="$PRIVATE_IPA" python3 tests/host/check-obelisk.py
MADEIRA_OBELISK_PAYLOAD="$PWD/.local/obelisk/215" bash tools/build/package-ipa.sh
```

Run the last step on macOS with the project's normal build prerequisites. Xcode also accepts the same absolute path as a command-line build setting. With no setting the phase removes stale outputs. With it, validation runs before copying and signing nested frameworks, with the Xcode identity or ad hoc before the enclosing ad hoc signature. Never link either optional dylib into the main executable. Keep the app at iOS 18.0. Core ABI 5 (minimum 17.4) imports __mh_execute_header. DXMTNative requires 27.2. Installation policy for an embedded higher-minimum framework must be verified on target devices. Omit the optional payload for the universal build.

The bundled -24 probe guest's runtime ID differs from the digest of the flattened IPA tree. Both are pinned separately. Games require the -25 archive in runtime/linux-runtime.json with its own Wine, rootfs and Neptune binaries. A missing component, unrecognized manifest or different release blocks activation. Verify the actual archive structure on macOS with tests/host/check-linux-runtime.py and device installation before release.

Consult integration/ObeliskCore/SOURCES.md, its GPL terms and THIRD-PARTY-NOTICES.md. Source references are historical. The supplied source snapshot lacks the full matching native build inputs and patch trees. Hash and ABI verification establishes the identity of these supplied files only. Distribution requires separate rights and corresponding-source review.

For offline validation, keep the SHA-256 pinned Voile archive in the ignored
`.local/obelisk/voile-v26.3.0-25.tar.xz` and run
`python3 tests/host/check-linux-runtime.py` (Python 3.11+ and Swift).
On Linux Python supplies xz decompression. On Apple hosts the app uses
Compression and CryptoKit. Both execute the Swift tar reader and activation
transaction, then compare every file digest, mode and symlink target with
the archive. The three sibling trees are linux/root, linux/wine and
linux/windows. Only linux/wine is bound to /opt/wine for a game. This
check does not run Wine or any code from the archive.
