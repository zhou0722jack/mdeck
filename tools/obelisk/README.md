# Optional Wine Linux resources for Madeira 216 and 215

Use a local, unmodified public-id IPA. The extractor chooses the version by
whole-file SHA-256. Both versions have the same two arm64 binaries, framework
plists and 957-file guest tree. Only these four framework files and the guest
tree are extracted. Provisioning profiles, CodeResources, entitlements and
unrelated application files stay out of the destination.

Keep the source IPA, extracted files, Voile archive, derived products and
device output private. Do not upload them, include them in shared logs or
caches, or publish the resulting app. GitHub Actions rejects private inputs.
See [sources](../../integration/ObeliskCore/SOURCES.md) and
[third-party notices](../../THIRD-PARTY-NOTICES.md) for the outstanding
corresponding-source and distribution questions.

## Authenticate and extract

```sh
python3 tools/obelisk/payload.py --ipa "$PRIVATE_IPA"
python3 tools/obelisk/payload.py --root .local/obelisk/216
```

The default extraction destination is `.local/obelisk/<version>`. Extraction
refuses to overwrite an existing directory. Without arguments verification
prefers 216 and falls back to 215 if 216 is absent. For 215 use the matching
directory in all examples. Windows checks archive modes, including the 41
executable guest paths. Extract again on macOS to preserve POSIX permissions.
The verifier checks the guest ID separately from the digest of the flattened
paths and contents.

## Local macOS verification

The first test runs with Python alone on Windows. On macOS it additionally
builds synthetic arm64 iPhoneOS frameworks and an app, signs them ad hoc and
checks for tampering. The full host test invokes it automatically and adds
Swift loader, OS policy, installation and recovery checks.

```sh
python3 tests/host/check-obelisk-payload.py
MADEIRA_TEST_IPA="$PRIVATE_IPA" python3 tests/host/check-obelisk.py
python3 tests/host/check-linux-runtime.py .local/obelisk/voile-v26.3.0-25.tar.xz
```

The Voile check requires Python 3.9+ and Swift. It validates the
[archive pin](../../runtime/linux-runtime.json), runs the Swift tar reader
and activation transaction, and compares file digests, modes and link targets.
The diagnostic guest ships Wine -24. Games use -25, with sibling trees
`linux/root`, `linux/wine` and `linux/windows`. Only `linux/wine` is bound
at `/opt/wine` for games. These checks do not execute any guest code.
The optional `verify_voile` check downloads only the public pinned release to
the temporary directory on a macOS runner. It never uploads or caches that
archive. It runs independently of IPA packaging and private app inputs.

With the normal iOS build prerequisites in place, verify a local signed
Debug app without generating an IPA.

```sh
MADEIRA_VERIFY_ONLY=1 MADEIRA_OBELISK_PAYLOAD="$PWD/.local/obelisk/216" \
  bash tools/build/package-ipa.sh
```

Xcode also accepts the absolute path as a build setting. The phase checks
the source and the embedded copies before replacing the embedded signatures.
It uses the Xcode signing identity or ad hoc signing. The local verification
command checks the nested and enclosing signatures and the app export
`__mh_execute_header` needed by ObeliskCore ABI 5. Neither framework may
be linked at startup. When the setting is empty the phase removes any stale
optional resources, preserving the iOS 18.0 universal build.

## Device checks still required

1. On an older device, install the universal build, launch and exercise Wine
   iOS. Confirm a saved Linux selection cannot cause DXMTNative to load.
   ObeliskCore targets 17.4 but DXMTNative requires 27.2. Record separately
   whether the device permits installing a development-signed enhanced build
   containing a higher-minimum framework. If installed on an older OS, the
   game route must stay disabled and Wine iOS must remain usable.
2. On iOS 27.2 or later, install a development-signed enhanced build, enable
   JIT, and run the Wine version and Windows command diagnostics. Restart
   Madeira before each additional session. Test Notepad input and clean exit.
3. Install the pinned -25 archive from Settings → Runtimes → Wine Linux.
   Start a supported, locally owned game with Wine Linux in a fresh process.
   Check for actual gameplay, controller input, repeat frames, clean exit and
   a successful second launch with the existing prefix after restarting.
4. Inspect `Documents/obelisk-linux-result.json` locally. Record device and
   OS, runtime version, game build, exit code and frame counters. A completed
   game check requires `mode=game`, `verified=true`, zero exit status and
   positive `rendered_game_frames`. A launcher window alone cannot pass.
   Record gameplay observations separately. Keep raw game logs and account
   data private.
