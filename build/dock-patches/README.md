# Madeira's Dock patches

Changes to Madeira Dock (the `madeira-dock` submodule) that live in this
repository until they are in Dock's own repository. `apply.sh` applies them,
in file-name order, to the `madeira-dock` working tree before
`build/madeira-dock/build.sh` builds `dockhost.exe`; it skips a patch that is
already applied, and `apply.sh --revert` takes them out. The `madeira-dock`
submodule pin does not change.

| Patch | What it fixes |
|---|---|
| `0001-scm-start-steam-client-service-before-ceg-request.patch` | Starts Valve's registered Steam Client Service before the custom-executable (CEG) request, so the request does not fail with 55 while the client's own demand start is still in progress under emulation (`MADEIRA_DOCK_CEG_SERVICE_START=0` skips it) |
| `0002-launch-retry-ceg-request-after-remote-call-failed.patch` | Sends a CEG request that failed with 55 (RemoteCallFailed) again, up to 3 times, 1.5 s apart |
| `0003-launch-start-when-ceg-already-prepared.patch` | Starts the game when Valve's client answers OK with no job, because it already prepared this account's executables (every launch after the first; Black Ops stopped with code 49 here until Repair) |
| `0004-main-report-a-crash-before-the-host-ends.patch` | When the host process crashes (an exception on one of Valve's client's threads, such as a DLL it loads), writes `host-unhandled-exception=<code>` and `probe-result=60` before the process ends, so the starting screen shows an error instead of waiting forever at "Waiting for Steam to confirm this game's license". The client's own crash filter still runs after it. `MADEIRA_DOCK_CRASH_REPORT=0` turns it off |
| `0005-launch-log-why-code-42.patch` | Log only: when the launch ends with 42 because Steam's ActiveProcess / Steam keys cannot be opened or the pid values cannot be published, logs which key, which value, the registry status and the existing value's type and size (`launch-discovery-open-*`, `launch-discovery-publish-*` events). The result is the same 42 as before |
| `0006-launch-open-or-create-the-steam-keys.patch` | When Steam's `ActiveProcess` (current user) or `Steam` (machine, 32-bit view) key cannot be opened, waits 1 s, tries once more and creates the key if it is still missing (event `launch-registry-created`), so the launch no longer ends with 42 on a prefix without them. `MADEIRA_DOCK_REGISTRY_CREATE=0` keeps open-only |
| `0009-launch-accept-same-folder-install-dir.patch` | Result 41 (`launch-install-directory-mismatch=1`) for every external-drive Steam game on 187/188: when Valve's client names the install folder with other text than the expected `C:\External\...` path, opens both and accepts them only if they are the same directory (volume serial + file index, both directories). Logs `launch-install-directory-actual-len` / `-expected-len` / `-common-prefix` / `-samefile-open` / `-samefile` (numbers only). Never accepts a different folder. `MADEIRA_DOCK_INSTALL_DIR_SAMEFILE=0` keeps the text-only check (the numbers are still logged) |
| `0010-launch-report-install-dir-paths.patch` | Log only: at result 41, writes the full actual and expected install folders, the `path` lines of the client's two `libraryfolders.vdf` files and where the app's manifest is, into the Dock report |
| `0011-launch-wait-for-the-drive-library.patch` | When Valve's client names a folder that does not exist while the game's folder and record do (result 41 on drive games), keeps asking for up to 60 s and stops 5 s after content_log.txt says the library was loaded. Never accepts another folder. On only with `MADEIRA_DOCK_WAIT_LIBRARY=1` (internal test builds); `0` off. At result 41 it also logs how many of the library's records the host can read |

A patch must apply on the current `madeira-dock` pin. When the pin moves,
rebase the patches onto it (or drop a patch the new pin already covers).
