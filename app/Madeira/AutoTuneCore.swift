//
//  AutoTuneCore.swift
//  Madeira
//
//  (auto-tune) The part of auto-tune that needs no app: the rule model, the rule
//  table, the log scan, which rule fits a run, and whether a fix that was tried
//  stays. Foundation only, so the host test can build it with swiftc on its own.
//
//  A rule says: when a game ended this way (it crashed, iOS closed it) and its log
//  has every one of these lines and none of those, adding these lines to the
//  game's own config is worth one try. Every rule names our own logs that showed
//  the line ("evidence"); a rule without evidence is refused when the table loads.
//  Rules are written by us from our own fixes, not taken from anywhere else.
//
//  Nothing here writes a file. AutoTune.swift reads the log, keeps the per-game
//  state and goes through Get Help's shared Apply and Undo (GetHelp.apply with
//  source .autoTune(rule id)).
//

import Foundation

enum AutoTuneCore {

    // MARK: Model

    /// How a run ended, as auto-tune sorts it.
    enum Ending: String, Codable, CaseIterable {
        /// It stopped by itself: a Windows error, an exit code other than 0, or no window.
        case crashed
        /// Madeira itself went away while the game ran in the foreground (a crash, or iOS ending it for memory).
        case killed
        /// The player ended it, or it ended with exit code 0. Step 4 adds "played-slow" and "played-choppy".
        case played
    }

    struct Line: Codable, Equatable {
        var key: String
        var value: String
        /// One plain sentence for the card: what the line does.
        var plain: String
    }

    struct Rule: Codable, Equatable {
        /// Lower-case letters, digits and "-": the record's "auto-tune:<id>" tag.
        var id: String
        /// Which endings it is for: "crashed", "killed" (and later "played-slow", "played-choppy").
        var when: [String]
        /// Regular expressions; every one must match some line of the run's log.
        var all: [String]
        /// Regular expressions; none may match any line (for example: the fix is on already).
        var none: [String]?
        var lines: [Line]
        /// Only for builds from / until this one ("0.2.48"), both included.
        var fromBuild: String?
        var untilBuild: String?
        /// What Madeira saw, in plain words, for the card.
        var reason: String
        /// Our own logs that showed it (Send Log or Sentry ids, a games/ note).
        var evidence: [String]
        /// (auto-fix) true: Madeira applies it by itself elsewhere (JITPoolAuto), so `pick` never offers it; the table
        /// only lets the verdict judge it and take it out again when the next run fails the same way.
        var auto: Bool? = nil
        /// (auto-fix-log-rules) Only for rules from Get Help's log-rules table: "fix" = the fix was device-tested
        /// against this exact log line; "line" = the line is proven but the fix is not. nil (the built-in rules) = proven.
        var proof: String? = nil
        /// (auto-fix-log-rules) Not for a game whose name holds one of these words (any case), as Get Help skips it.
        var notFor: [String]? = nil

        /// (auto-fix-log-rules) Only the "Fix this game" tap may apply it: its fix is not device-proven.
        var tapOnly: Bool { proof != nil && proof != "fix" }
    }

    // MARK: The rule table

    /// The rules this build ships. JSON, so a signed copy can later come the same way as the
    /// recommendations (RemoteRecs) and go through the same `rules(from:)`.
    static let builtInJSON = #"""
    [
      {
        "id": "avx-vex-illegal",
        "when": ["crashed"],
        "all": ["Unhandled illegal instruction",
                "\\[guest-code\\] .*\\): c[45] "],
        "none": ["MADEIRA_FEX_AVX=[12]"],
        "lines": [{"key": "env.MADEIRA_FEX_AVX", "value": "1",
                   "plain": "Turns on AVX and AVX2 for this game (the same as Game details > Compatibility > AVX and AVX2)."}],
        "reason": "The game stopped on an AVX instruction, and AVX is off for it.",
        "evidence": ["Sentry 7848583628 (Blue Prince, Nov 15): [guest-code] bytes c4 c1 68 c2 d8 0e (a VEX, so AVX, instruction) at the illegal instruction, AVX off",
                     "Not for Sentry 7853042697 (Minecraft Dungeons II, Nov 17): illegal instruction with AVX already on (MADEIRA_FEX_AVX=1 in its log) and no VEX bytes logged"]
      },
      {
        "id": "big-reserve-oversize",
        "when": ["crashed"],
        "all": ["\\[jumbo\\] kernel-pick reserve failed \\(0xc0000017\\)",
                "\\[oversize\\] ml1298 unhinted reserve .* would serve it in part"],
        "lines": [{"key": "oversize-reserve", "value": "1",
                   "plain": "Lets the game reserve more memory than fits, in part (Game details > Large memory reservations)."}],
        "reason": "The game asked for a very large block of memory and did not get it.",
        "evidence": ["Sentry 2G/2M/2N/2P (Plants vs Zombies RH, Test 8): [jumbo] kernel-pick reserve failed (0xc0000017); oversize-reserve = 1 fixed the crash in the player's next 2 runs",
                     "The same runs have [oversize] ml1298 '... does not fit the map and fails; oversize-reserve = 1 ... would serve it in part' (said only while it is off). games/subliminal-oversize-2026-11-17.md: with it on, the line is a different one (commit ... failed) and the rule does not fit"]
      }
      ,
      {
        "id": "jit-pool-auto",
        "when": ["crashed", "killed"],
        "all": ["\\[jit-pool\\] EXHAUSTED"],
        "auto": true,
        "lines": [{"key": "pool-split", "value": "1", "plain": "A bigger JIT memory pool for this game."},
                  {"key": "env.MADEIRA_X64_IMAGE_NOCOPY", "value": "1", "plain": "Does not copy pure 64-bit DLLs into the JIT pool."}],
        "reason": "The game ran out of JIT memory, so Madeira gave it a bigger pool.",
        "evidence": ["Slay the Spire 2 and Satisfactory (jit-pool-auto): [jit-pool] EXHAUSTED before the logo, fixed by these two lines",
                     "Cyberpunk 2077 (0.2.181 iPad, madeira-last-game-log_cyberpunk-14-12.txt): the same two lines were in the config and redprelauncher.exe crashed in PocoFoundation.dll; without NOCOPY it reached the title"]
      }
    ]
    """#

    struct Loaded {
        var rules: [Rule]
        /// Why a rule was left out, one line each (logged by the app).
        var refused: [String]
    }

    static let endingNames = Set(Ending.allCases.map(\.rawValue))

    /// Decodes a rule table and keeps only rules that are whole: a usable id (once), known
    /// endings, patterns that compile, at least one config line, a reason and evidence.
    static func rules(from data: Data) -> Loaded {
        guard let decoded = try? JSONDecoder().decode([Rule].self, from: data) else {
            return Loaded(rules: [], refused: ["the rule table is not valid JSON"])
        }
        return validated(decoded)
    }

    /// Keeps only rules that are whole (see `rules(from:)`); `taken`: ids in use already (another table).
    static func validated(_ decoded: [Rule], taken: Set<String> = [], refused earlier: [String] = []) -> Loaded {
        var kept: [Rule] = [], refused: [String] = earlier, seen = taken
        let idChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        for rule in decoded {
            let problem: String? = {
                if rule.id.isEmpty || rule.id.unicodeScalars.contains(where: { !idChars.contains($0) }) { return "bad id" }
                if seen.contains(rule.id) { return "id used twice" }
                if rule.when.isEmpty || rule.when.contains(where: { !endingNames.contains($0) }) { return "unknown ending" }
                if rule.all.isEmpty { return "no log line to look for" }
                if (rule.all + (rule.none ?? [])).contains(where: { (try? NSRegularExpression(pattern: $0)) == nil }) { return "a pattern does not compile" }
                if rule.lines.isEmpty { return "no config line" }
                for line in rule.lines {
                    let key = line.key.trimmingCharacters(in: .whitespaces)
                    if key.isEmpty || key.hasPrefix("#") || key.contains("=") || key != line.key { return "bad key \(line.key)" }
                    if (line.key + line.value).contains(where: { $0.isNewline }) || line.value.trimmingCharacters(in: .whitespaces).isEmpty { return "bad value for \(line.key)" }
                    if line.plain.isEmpty { return "no plain words for \(line.key)" }
                }
                if Set(rule.lines.map(\.key)).count != rule.lines.count { return "a key twice" }
                if rule.reason.isEmpty { return "no reason" }
                if rule.evidence.isEmpty || rule.evidence.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) { return "no evidence from our logs" }
                if let f = rule.fromBuild, build(f) == nil { return "fromBuild is not a build number" }
                if let u = rule.untilBuild, build(u) == nil { return "untilBuild is not a build number" }
                return nil
            }()
            if let problem { refused.append("\(rule.id.isEmpty ? "?" : rule.id): \(problem)") }
            else { kept.append(rule); seen.insert(rule.id) }
        }
        return Loaded(rules: kept, refused: refused)
    }

    static let builtIn: Loaded = rules(from: Data(builtInJSON.utf8))

    // MARK: Get Help's log rules (auto-fix-log-rules, Dec 18)

    // mdeck: 216 source table. Drop report identifiers, keep matching and proof levels.
    // All five previously unversioned switches are implemented by the 216 backend.
    static let backendVersion = "0.2.216"
    // BEGIN log-rules.json
    static let logRulesJSON = ##"""
{
  "rules": [
    {
      "id": "msiexec64-missing",
      "proof": "line",
      "when": [
        "crashed",
        "killed",
        "stuck"
      ],
      "all": [
        "msiexec\\.exe(?:\\\\?\"|\")?:? c0000135|msiexec\\.exe ended itself with Windows error 0xC0000135"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_MSIEXEC64",
          "value": "1",
          "plain": "Adds the 64-bit Windows installer program, which this setup needs."
        },
        {
          "key": "env.MADEIRA_MSI_CA_WAIT_PROC",
          "value": "1",
          "plain": "Stops an installer from waiting forever when its helper fails."
        }
      ],
      "min_build": 213,
      "say": "A 64-bit installer this game runs (for example .NET) hung because Madeira was missing the 64-bit Windows installer program. Apply the fix below, then start the game again.",
      "reason": "x64 MSI installers start system32\\msiexec.exe, which our bundle only has as 32-bit, so the install waits forever.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / msiexec64-missing"
      ]
    },
    {
      "id": "dotnet-gc-region",
      "proof": "fix",
      "when": [
        "crashed"
      ],
      "all": [
        "GC heap initialization failed with error 0x8007000E"
      ],
      "not_for": [
        "baldur"
      ],
      "lines": [
        {
          "key": "env.DOTNET_GCRegionRange",
          "value": "400000000",
          "plain": "Makes the .NET runtime reserve a smaller block of memory space, one that iOS allows."
        },
        {
          "key": "env.DOTNET_EnableWriteXorExecute",
          "value": "0",
          "plain": "Turns off a .NET memory protection mode that fails at start here."
        }
      ],
      "min_build": 0,
      "say": "The game's .NET runtime tried to reserve more memory space than iOS allows. The two lines below make it ask for less.",
      "reason": "The game's .NET runtime tried to reserve more memory space than iOS allows.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / dotnet-gc-region"
      ]
    },
    {
      "id": "dotnet-wxe-assert",
      "proof": "fix",
      "when": [
        "crashed"
      ],
      "all": [
        "m_pRegionToGenTableImmediate"
      ],
      "lines": [
        {
          "key": "env.DOTNET_EnableWriteXorExecute",
          "value": "0",
          "plain": "Turns off a .NET memory protection mode that fails at start here."
        }
      ],
      "min_build": 0,
      "say": "The game's .NET runtime stopped on an internal check a few seconds after start. The line below turns off the .NET mode that trips it.",
      "reason": "The game's .NET runtime stopped on an internal check a few seconds after start.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / dotnet-wxe-assert"
      ]
    },
    {
      "id": "unity-mono-swap-loop",
      "proof": "fix",
      "when": [
        "killed",
        "crashed"
      ],
      "all": [
        "\\[lse-fex-stats\\] swaps=\\d+ .*same-value-unprotected=\\d{6,} "
      ],
      "none": [
        "\\[madeira-env\\] game MADEIRA_SMC_HOT_PAGE=0\\s*$"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_SMC_HOT_PAGE",
          "value": "0",
          "plain": "Keeps the game's own code pages protected, which stops a loop that makes loading crawl."
        }
      ],
      "min_build": 0,
      "say": "The game was stuck repeating the same memory swap hundreds of thousands of times, so it loaded very slowly. The line below stops that loop.",
      "reason": "Same-value swap loop on unprotected code pages.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / unity-mono-swap-loop"
      ]
    },
    {
      "id": "unity-video-0xc00d36bb",
      "proof": "line",
      "when": [
        "stuck",
        "crashed"
      ],
      "all": [
        "WindowsVideoMedia error 0xc00d36bb"
      ],
      "none": [
        "\\[madeira-env\\] game MADEIRA_WG_64BIT=1\\s*$"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_WG_64BIT",
          "value": "1",
          "plain": "Uses the 64-bit video decoder so the game's videos can play."
        },
        {
          "key": "env.MADEIRA_WG_VIDEO_FORMAT",
          "value": "argb32",
          "plain": "Hands video frames to the game in a format it can draw."
        },
        {
          "key": "env.MADEIRA_D3D11_NO_VIDEO_DEVICE",
          "value": "1",
          "plain": "Makes the game use its simpler video path."
        }
      ],
      "min_build": 181,
      "say": "The game couldn't play one of its videos (Windows video error 0xc00d36bb), which can leave a black screen. The same lines fixed this in Silksong and Planet Crafter; try them for this game.",
      "reason": "Unity video playback fails in our media stack; the 64-bit decoder path fixes it.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / unity-video-0xc00d36bb"
      ]
    },
    {
      "id": "d3d12-dual-source-blend",
      "proof": "line",
      "when": [
        "crashed",
        "stuck"
      ],
      "all": [
        "index\\(1\\) that is required for blending"
      ],
      "lines": [
        {
          "key": "dxil-dual-source",
          "value": "1",
          "plain": "Lets DirectX 12 shaders use dual-source blending on Metal."
        }
      ],
      "min_build": 205,
      "say": "A DirectX 12 shader failed to build on Metal because it uses dual-source blending. The line below turns on our fix for that.",
      "reason": "Metal refuses the shader without dual-source output index(1).",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / d3d12-dual-source-blend"
      ]
    },
    {
      "id": "dsound-div-zero",
      "proof": "line",
      "when": [
        "crashed"
      ],
      "all": [
        "exception 0xc0000094 at 0x[0-9a-fA-F]+ \\(DSOUND\\.dll\\+0x[0-9a-fA-F]+\\)"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_DSOUND_LISTENER_LOCK",
          "value": "1",
          "plain": "Stops the game's 3D sound updates from racing the sound mixer."
        },
        {
          "key": "env.MADEIRA_DSOUND_ZERO_ALIGN_GUARD",
          "value": "1",
          "plain": "Skips a broken sound instead of crashing, and writes a [dsound-guard] line to the log."
        }
      ],
      "min_build": 205,
      "say": "The game's sound mixer crashed on a divide by zero (a sound buffer with a broken format). The two lines below turn on our sound-mixer fixes for that.",
      "reason": "Wine's dsound mixer divides by the sound buffer's block size, which was 0.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / dsound-div-zero"
      ]
    },
    {
      "id": "pvz-fusion-jit-pool-full",
      "proof": "line",
      "when": [
        "crashed",
        "killed",
        "stuck"
      ],
      "all": [
        "PlantsVsZombiesRH|name:plantsvszombiesrh",
        "EXEC ALLOC FAILED.*JIT pool exhausted|JIT pool: (\\d+) MB, peak use \\1 MB of \\1 MB"
      ],
      "lines": [
        {
          "key": "pool",
          "value": "512",
          "plain": "Gives this game more room for translated code. It ran out of room and closed."
        }
      ],
      "min_build": 212,
      "say": "The game ran out of room for its translated code while starting and closed. Apply the fix below, then start the game again.",
      "reason": "PvZ Fusion (MelonLoader) filled a 256 MB JIT pool (player madeira.cfg pool = 256); code allocation failed and the game ended 0xC000012D. The game's own pool line wins over madeira.cfg (MadeiraConfig.gameValue(\"pool\"), already in 212: its log line says 'via madeira.cfg pool' vs 'the game's settings'). 512, not the 896 default, because the reports come from 3.8 GB iPhone12,1.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / pvz-fusion-jit-pool-full"
      ]
    },
    {
      "id": "zomboid-memory-no-swap",
      "proof": "line",
      "when": [
        "crashed",
        "killed"
      ],
      "all": [
        "Game in this report: Project Zomboid",
        "iOS memory warning #\\d+: \\d+ MB in use, \\d+ MB left before iOS ends Madeira \\| mem-split: donor \\d+/\\d+ MB \\(\\d+ guarded\\), swap file 0 MB"
      ],
      "lines": [
        {
          "key": "swap-mb",
          "value": "4096",
          "plain": "Lets Madeira move up to 4 GB of the game's memory into a file, so iOS doesn't close it while a world loads."
        },
        {
          "key": "swap-mode",
          "value": "2",
          "plain": "Puts the game's whole memory blocks into that file, not only the large ones."
        }
      ],
      "min_build": 0,
      "say": "Project Zomboid used up the iPhone's memory while the world was loading, so iOS closed Madeira. The two lines below let Madeira move part of the game's memory into a file. Apply them, then load the world again.",
      "reason": "World load climbs to the iOS memory limit with no swap file in use (swap file 0 MB).",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / zomboid-memory-no-swap"
      ]
    },
    {
      "id": "metal-rg32-ulong-atomics",
      "proof": "line",
      "when": [
        "crashed",
        "killed"
      ],
      "all": [
        "validateWithDevice:\\]:\\d+: failed assertion `Texture Descriptor Validation|does not support ulong texture atomics, so MTLPixelFormatRG32Uint",
        "\"loadedDirectX\" : \"[^\"]*DX12"
      ],
      "none": [
        "has (?:width|height|depth) of zero"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_D3D12_RG32_APPLE9",
          "value": "1",
          "plain": "Stops Madeira from asking this iPhone's graphics chip for a texture feature it doesn't have (only A16 and older chips; no effect on newer ones)."
        },
        {
          "key": "env.MADEIRA_D3D12_CAPS_BY_FAMILY",
          "value": "1",
          "plain": "Tells the game which graphics features this chip really has, so it doesn't pick ones it can't run."
        }
      ],
      "min_build": 216,
      "say": "The game crashed when iOS's graphics system refused a texture it asked for: this iPhone's graphics chip doesn't have a feature Madeira asked for. Apply the fix below, then start the game again.",
      "reason": "madeira_d3d12 gives RG32Uint UAV textures 64-bit atomic usage on every GPU; A15/A16 (Apple8, not Mac) have no 64-bit texture atomics and Metal aborts at texture creation.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / metal-rg32-ulong-atomics"
      ]
    },
    {
      "id": "vex-opcode-avx-off",
      "proof": "line",
      "when": [
        "crashed"
      ],
      "all": [
        "\\[illegal-x64\\] c000001d state\\.rip=[0-9a-f]{9,} bytes\\(-16\\.\\.\\+31, rip is 17th\\)=(?:[0-9a-f?]{2} ){16}(?:c5 |c4 [02468ace][1-3] )"
      ],
      "none": [
        "\\[game-cfg\\][^\\n]*MADEIRA_FEX_AVX=[12]",
        "\\[madeira-env\\] game MADEIRA_FEX_AVX=[12]"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_FEX_AVX",
          "value": "1",
          "plain": "Turns on AVX and AVX2, the processor instructions this program stopped on."
        }
      ],
      "min_build": 0,
      "say": "The program stopped on an AVX instruction, which Madeira leaves off unless a game asks for it. The line below turns AVX on for this game. Apply it, then start the game again.",
      "reason": "A 64-bit program hit a VEX-encoded (AVX) instruction with AVX off: c000001d with c4/c5 at the faulting RIP.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / vex-opcode-avx-off"
      ]
    },
    {
      "id": "jit-pool-cfg-too-small",
      "proof": "line",
      "when": [
        "crashed"
      ],
      "all": [
        "JIT pool overridden to (?:2[5-9]\\d|[34]\\d\\d)MB via madeira\\.cfg pool",
        "\\[jit-pool\\] EXHAUSTED \\(image"
      ],
      "none": [
        "JIT pool overridden to \\d+MB via the game's settings"
      ],
      "lines": [
        {
          "key": "pool",
          "value": "896",
          "plain": "Gives this game Madeira's normal amount of code memory; the main settings file had made it much smaller."
        }
      ],
      "min_build": 0,
      "say": "Madeira's main settings file makes the code memory much smaller than normal, and this game ran out of it while loading its files. The line below gives this game the normal size. Apply it, then start the game again.",
      "reason": "A 'pool = 256..499' line in madeira.cfg shrank the JIT pool; the game's DLL copies then exhausted it.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / jit-pool-cfg-too-small"
      ]
    },
    {
      "id": "bo3-kernelbase-null-call",
      "proof": "fix",
      "when": [
        "crashed"
      ],
      "all": [
        "blackops3\\.exe",
        "CALL blackops3\\.exe\\+0x212d84c"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_LDR_WINDOWS_ORDER",
          "value": "1",
          "plain": "Lists Windows' system files in the order Windows uses, so Black Ops III's start-up check finds what it looks for."
        },
        {
          "key": "env.MADEIRA_KB_STUBS",
          "value": "1",
          "plain": "Shows Black Ops III the full list of Windows system functions it walks at start."
        }
      ],
      "min_build": 209,
      "say": "Black Ops III closed during its start-up check: it looked for a Windows system function in a list that was in a different order than on Windows, found nothing and crashed. Apply the fix below (Black Ops III's recommended lines), then start the game again.",
      "reason": "BO3's start-up check walks the first loaded module's exports (kernelbase in ARM64EC, 1435 names), matches none, and calls the NULL result (call r10 at blackops3.exe+0x212d849). LDR_WINDOWS_ORDER (Windows module order) and KB_STUBS (full export list) got the owner's runs past it since 0.2.84.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / bo3-kernelbase-null-call"
      ]
    },
    {
      "id": "bo3-exe-pool-copy-full",
      "proof": "fix",
      "when": [
        "crashed",
        "killed"
      ],
      "all": [
        "blackops3\\.exe",
        "\\[jit-pool\\] EXHAUSTED \\(image [^)]*\\+0x1d75bc00\\)"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_X64_IMAGE_NOCOPY",
          "value": "1",
          "plain": "Runs the game's very large program file in place instead of copying it into translated-code memory."
        },
        {
          "key": "pool-split",
          "value": "1",
          "plain": "Lets translated-code memory use the space on both sides of the main thread's stack."
        },
        {
          "key": "env.MADEIRA_LDR_WINDOWS_ORDER",
          "value": "1",
          "plain": "Lists Windows' system files in the order Windows uses, so Black Ops III's start-up check finds what it looks for."
        },
        {
          "key": "env.MADEIRA_KB_STUBS",
          "value": "1",
          "plain": "Shows Black Ops III the full list of Windows system functions it walks at start."
        }
      ],
      "min_build": 209,
      "say": "Black Ops III's program file is very large (471 MB) and there was no single free space big enough to copy it into Madeira's translated-code memory, so it could not start. Apply the fix below (Black Ops III's recommended lines), then start the game again.",
      "reason": "blackops3.exe is 0x1d75bc00 bytes; a split JIT pool (A+B around the main stack) has no contiguous run that size once helpers used part of A. NOCOPY runs it at its PE address; the next run on the same iPad had no EXHAUSTED. LDR_WINDOWS_ORDER + KB_STUBS are added because that next run then hit the kernelbase null call.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / bo3-exe-pool-copy-full"
      ]
    },
    {
      "id": "short-map-wow-slot",
      "proof": "line",
      "when": [
        "crashed",
        "stuck",
        "killed"
      ],
      "all": [
        "\\[wow-window\\] SHORT MAP: the map ends at 0x71[4-9a-f][0-9a-f]{7}\\b",
        "guest-window-reserve|main-process reserve FAILED"
      ],
      "none": [
        "\\[short-map-wow\\] placeholder reserved"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_SHORT_MAP_WOW_SLOT",
          "value": "1",
          "plain": "Keeps a block of memory space free for this game's 32-bit program, which this device's smaller memory map otherwise leaves no room for."
        }
      ],
      "min_build": 216,
      "say": "This game's 32-bit program could not start because this device's memory map is smaller than usual and Madeira's own code memory sat in the only place it fits. Apply the fix below, then start the game again.",
      "reason": "On a 454 GB address map (ends 0x7180000000) the JIT pool's RW alias takes the only 4 GB slot a 32-bit guest window can use, and the free-VA rule refuses a window anyway.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / short-map-wow-slot"
      ]
    },
    {
      "id": "d3d12-wavesize",
      "proof": "line",
      "when": [
        "crashed",
        "stuck",
        "killed"
      ],
      "all": [
        "\\[madeira-d3d12\\] \\w+ conversion failed: compile/link failed \\(dxil backend, code 6\\)"
      ],
      "none": [
        "\\[madeira-ir\\] d3d12-wavesize: on"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_D3D12_WAVESIZE_FIX",
          "value": "1",
          "plain": "Lets Madeira convert graphics shaders that Apple's shader converter refuses because of the GPU wave size they ask for."
        }
      ],
      "min_build": 216,
      "say": "Some of this game's graphics shaders could not be converted for the iPhone/iPad GPU because they ask for a specific GPU wave size. Apply the fix below, then start the game again. If the screen stays black, send a new report.",
      "reason": "Apple's Metal Shader Converter refuses a DXIL shader with a [WaveSize] attribute (IRErrorCodeUnsupportedWaveSize = 6 in metal_irconverter.h); the pipeline is never made. Apple GPUs run 32-wide, so the fix drops a WaveSize that allows 32 and converts again. Whether the refused shaders cause the black screen is NOT proven.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / d3d12-wavesize"
      ]
    },
    {
      "id": "witcher3-32gb-reserve-half",
      "proof": "line",
      "when": [
        "crashed"
      ],
      "all": [
        "witcher3\\.exe",
        "\\[jumbo-limits\\] NtAllocateVirtualMemory [^\\n]*size=0x800000000 type=0x2000 [^\\n]*st=0xc0000017"
      ],
      "none": [
        "\\[jumbo-half\\]",
        "MADEIRA_JUMBO_HALF=1"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_JUMBO_HALF",
          "value": "1",
          "plain": "When The Witcher 3 asks for a 32 GB block of address space that does not fit on this device, Madeira gives it 16 GB instead of refusing."
        }
      ],
      "min_build": 212,
      "say": "The Witcher 3 asks Windows for a 32 GB block of address space at start. It does not fit on this device, the request was refused, and the game crashed because it does not expect a refusal. Apply the fix below, which gives the game half that size, then start the game again. If it still closes, send a new report.",
      "reason": "witcher3.exe reserves 0x800000000 (32 GB, MEM_RESERVE, PAGE_READONLY) with no address; the guest window's biggest hole is ~7 GB, so it fails with c0000017 and the game writes through the NULL result ~0.2 s later. MADEIRA_JUMBO_HALF (in 212 and 215 source) gives a power-of-two reserve-only request that found no hole half its size at a half-aligned slot below 0x7c00000000; the logs show slot 0x7800000000+16GB CLEAR. Untested on device; a commit past 16 GB would fault. Discord tip 'Witcher 3: 32 GB memory reservation fails on small devices; reserving half works' (INDEX.md line 282).",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / witcher3-32gb-reserve-half"
      ]
    },
    {
      "id": "mcd-startup-code-202",
      "proof": "fix",
      "when": [
        "crashed",
        "stuck"
      ],
      "all": [
        "Dungeons-Win64-Shipping",
        "Exception: Code: 202 Address: 70[0-9A-F]+",
        "Unhandled exception code [0-9a-f]+ flags 0 addr 0x70[0-9a-f]+"
      ],
      "none": [
        "game MADEIRA_MCD_FIXES=1"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_MCD_FIXES",
          "value": "1",
          "plain": "Turns on Minecraft Dungeons' start-up guards, so the game gets past the crash right after it starts."
        }
      ],
      "min_build": 212,
      "say": "Minecraft Dungeons crashed right after it started, before its window showed. Apply the fix below (Minecraft Dungeons' start-up guards), then start the game again.",
      "reason": "Without env.MADEIRA_MCD_FIXES the game raises exception 0x202 at a 0x70xxxxxxxx address and dies unhandled a few seconds in. mcd-ntdll-guards (port of zeolsas's willfaust/Madeira PR #677) guards ntdll token/protect outputs; the mcd_protect_impl code is in 212 (its log line shows in 212 runs with the switch on).",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / mcd-startup-code-202"
      ]
    },
    {
      "id": "yakuza-kiwami2-32gb-reserve-half",
      "proof": "line",
      "when": [
        "crashed"
      ],
      "all": [
        "[Yy]akuza[Kk]iwami2_[Rr]\\.exe",
        "\\[exact-fit\\] padded 0x800010000 failed; exact 0x800000000 failed too"
      ],
      "none": [
        "\\[jumbo-half\\]",
        "MADEIRA_JUMBO_HALF=1"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_JUMBO_HALF",
          "value": "1",
          "plain": "When Yakuza Kiwami 2 asks for a 32 GB block of address space that does not fit on this device, Madeira gives it 16 GB instead of refusing."
        },
        {
          "key": "oversize-reserve",
          "value": "0",
          "plain": "Turns off Large memory reservations for this game: it gave Yakuza Kiwami 2 only 1 GB of that block, and the game crashed writing past it."
        }
      ],
      "min_build": 212,
      "say": "Yakuza Kiwami 2 asks Windows for a 32 GB block of address space at start. It does not fit on this device, so the request was refused (or only 1 GB of it was real), and the game crashed writing into it. Apply the fix below, which gives the game a real 16 GB block, then start the game again. If it still closes, send a new report.",
      "reason": "YakuzaKiwami2_R.exe (Steam 3717340) reserves 0x800000000 (32 GB, MEM_RESERVE) with no address. Without oversize-reserve it fails (c0000017) and the game writes to NULL+0xC0000000 (rbx=rdi=0xc0000000) at +0x242a619. With oversize-reserve = 1 + oversize-reserve-min-mb the real part is 1024 MB and the game's commit at exactly +1024 MB fails (0xc0000019), then it writes there at +0x1e2d43a. So the game needs more than 1 GB of the block real. MADEIRA_JUMBO_HALF (in 212 and 215 source, per the Witcher 3 thread) serves a power-of-two reserve-only request with half its size at a half-aligned slot below 0x7c00000000; these logs show slot 0x7800000000+16GB CLEAR. oversize-reserve = 0 so the 1 GB path does not take the request first (order of the two paths in 215 not read; source is on the PC). Untested on device; a commit past 16 GB would fault.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / yakuza-kiwami2-32gb-reserve-half"
      ]
    },
    {
      "id": "wow-image-heal-rwx-refused",
      "proof": "line",
      "when": [
        "crashed"
      ],
      "all": [
        "\\[heal-host-prot\\] ml-erE251 wr-strip [^\\n]*4K-page prot=3 host-page prot=7",
        "\\[wr-strip\\] mprotect\\([^)]*, 7\\) FAILED errno=13"
      ],
      "none": [
        "MADEIRA_HEAL_HOST_PAGE_PROT=0"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_HEAL_HOST_PAGE_PROT",
          "value": "0",
          "plain": "When the game writes to a part of its own files that Windows says it may write to, Madeira makes that memory writable again in the simple way, instead of a way this device refuses."
        }
      ],
      "min_build": 212,
      "say": "The game stopped while loading one of its own files at start, because Madeira tried to make a piece of memory writable in a way this device does not allow. Apply the fix below, then start the game again. If it still closes, send a new report.",
      "reason": "A 32-bit game DLL (FFXIII: bink2w32.dll in DllMain) writes to its own WRITECOPY data page (Wine vprot 0x29, wants prot 3). Its 16 KB host page also holds an exec page (vprot 0x25), so heal-host-prot (ml-erE251, default on) asks mprotect for the union, 7 (RWX); the region's max protection is 3 (no X), so iOS refuses with EACCES (errno 13) and the write becomes c0000005. With env.MADEIRA_HEAL_HOST_PAGE_PROT = 0 the heal asks for the faulting page's own prot 3, which the region allows. The switch is read in the same function that prints the [heal-host-prot] ml-erE251 line, so any build that logs that line (212 does) has the off line. Side effect: the whole 16 KB host page becomes writable, as it was before ml-erE251. Untested on device.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / wow-image-heal-rwx-refused"
      ]
    },
    {
      "id": "poppy-main-exe-child-reserve",
      "proof": "line",
      "when": [
        "crashed",
        "killed",
        "stuck"
      ],
      "all": [
        "Poppy_Playtime-Win64-Shipping\\.exe",
        "\\[jit-pool\\] EXHAUSTED \\(image",
        "\\[main-exe\\] virtual_map_module = 0xc0000017"
      ],
      "none": [
        "MADEIRA_POOL_CHILD_RESERVE=0"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_POOL_CHILD_RESERVE",
          "value": "0",
          "plain": "Lets the game's large program file use the last few MB of translated-code memory that are normally kept back for helper programs."
        }
      ],
      "min_build": 215,
      "say": "Poppy Playtime's main program file (79 MB) did not fit in Madeira's translated-code memory by about 7 MB, so it could not start. Apply the fix below, then start the game again.",
      "reason": "The 79 MB exe copy fails only because of the 8 MB child-boot reserve (halo-pool-child-reserve, env.MADEIRA_POOL_CHILD_RESERVE, default 8 MB). Code (215 source, virtual_ios.c): limit = jit_pool_size - tail_resv - reserve; head place jumps the main-stack hole. From the log: limit 0x37754000-0xb010000 = 0x2c744000, minus 8 MB = 0x2bf44000; bump 0x250bc000 + want 0x4f24000 crosses the hole [0x26000000,0x27754000), so it is placed at 0x27754000 and ends at 0x2c678000: over the limit with the reserve by 0x734000 (7.2 MB), under it without by 0xcc000 (0.8 MB). Thin margin: a launch with more head use can still fail. Poppy has no Chromium child (the reserve exists for Halo's). Unproven on device.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / poppy-main-exe-child-reserve"
      ]
    },
    {
      "id": "amelia-nwjs-many-processes",
      "proof": "line",
      "when": [
        "crashed",
        "killed",
        "stuck"
      ],
      "all": [
        "Game in this report: Amelia and the Erotic Tentacle",
        "Game\\.exe \\((?:[4-9]|\\d\\d+)x\\)",
        "The JIT pool ran out \\d+x|\\[jit-pool\\] EXHAUSTED"
      ],
      "none": [
        "in-process-gpu"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_CHILD_ARGS",
          "value": "Game.exe --in-process-gpu",
          "plain": "Runs the game's graphics helper inside the game itself instead of as extra copies of Game.exe, so fewer programs share translated-code memory."
        }
      ],
      "min_build": 215,
      "say": "This game runs on NW.js (a built-in web browser) and started Game.exe 10 times; each copy took part of Madeira's translated-code memory until system files could not load. Apply the fix below, then start the game again.",
      "reason": "Proven: the pool head was full (bump 0x28120000 + want 0x134000 > limit 0x37944000 - tail 0xf020000 - 8 MB child reserve = 0x28124000) in the run where Game.exe started 10 times; the runs with Game.exe 2x peaked at 315 and 517 MB with no EXHAUSTED. Online (CrossOver NW.js guide, rayriffy.com/garden/nwjs-crossover-macos): --in-process-gpu is the fix for NW.js games under Wine. UNPROVEN: that the extra Game.exe were GPU-process restarts (the condensed report has no --type= lines) and that --in-process-gpu cuts them on Madeira.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / amelia-nwjs-many-processes"
      ]
    },
    {
      "id": "demon-slayer-pool-pair-below",
      "proof": "line",
      "when": [
        "crashed",
        "killed",
        "stuck"
      ],
      "all": [
        "APK-Win64-Shipping\\.exe",
        "pair above the window: .*single best was \\d+MB at 0x[0-9a-f]+, below the window",
        "The JIT pool ran out \\d+x|\\[jit-pool\\] EXHAUSTED"
      ],
      "none": [
        "pool-pair-below-wins"
      ],
      "lines": [
        {
          "key": "pool-split",
          "value": "1",
          "plain": "Lets translated-code memory use the space on both sides of the main thread's stack."
        },
        {
          "key": "pool-pair-below",
          "value": "1",
          "plain": "Lets translated-code memory also use the large free space below the game's program file."
        },
        {
          "key": "pool-pair-below-wins",
          "value": "1",
          "plain": "Uses that space whenever it gives more room than the two spaces above the program file."
        },
        {
          "key": "pool-mid",
          "value": "1",
          "plain": "Also uses the free space between those regions."
        }
      ],
      "min_build": 216,
      "say": "Madeira's translated-code memory was only about 450-490 MB for this game, so system files stopped loading. Apply the fix below, then start the game again.",
      "reason": "The split pool took two runs above the exe window (160+288 / 192+272 MB) while a 304-336 MB run below the window went unused: pool-pair-below is tried only when no pair above exists (StikJITHelper.swift 215, 'if pairA == nil && pairBelowOn'). pool-pair-below-wins lets the below pair replace a smaller above pair; model (pending-prs/pool-pair-below-wins/test) gives 624 / 576 MB, more with pool-mid. pool-pair-below + pool-mid worked on RE Requiem 188 iPhone ('[pool-pair-below] A=0x12e10c000+272MB below the window, B=0x16b814000+320MB above it, total=592MB', games/pages/resident-evil-requiem.notes.md). Untested for this game.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / demon-slayer-pool-pair-below"
      ]
    },
    {
      "id": "exe-window-carve-lego-batman",
      "proof": "line",
      "when": [
        "crashed",
        "killed",
        "stuck"
      ],
      "all": [
        "LEGOBatmanLotDK-Win64-Shipping\\.exe",
        "\\[exe-window\\] could NOT widen the window to \\d+MB",
        "first blocker in \\[0x148000000,",
        "c0000018"
      ],
      "none": [
        "exe-window-carve"
      ],
      "lines": [
        {
          "key": "env.MADEIRA_EXE_WINDOW_CARVE",
          "value": "1",
          "plain": "Keeps the memory space the game's 388 MB program file must load into, so nothing else takes it first."
        }
      ],
      "min_build": 216,
      "say": "The game's program file (388 MB) has to load at one fixed address, and something else took part of that space first. Apply the fix below, then close Madeira fully (swipe it away), open it again and start this game first.",
      "reason": "LotDK's exe is 388 MB, relocations stripped (charact 0x23), base 0x140000000. Madeira unmaps its early placeholder above the 128 MB window before widening the window, and a 4 MB malloc region took 0x148000000. exe-window-carve keeps the window's part of the placeholder instead (pending-prs/exe-window-carve). Whether the region was taken in the gap or after an earlier launch in the same app run is unproven. Untested on device.",
      "evidence": [
        "Madeira 216, AutoTuneCore.logRulesJSON / exe-window-carve-lego-batman"
      ]
    }
  ]
}
"""##
    // END log-rules.json

    /// One rule as Get Help's table (fixbook/log-rules.json) writes it. Only the fields auto-fix uses.
    struct LogRule: Decodable {
        var id: String
        var proof: String?
        var when: [String]?
        var all: [String]
        var none: [String]?
        var not_for: [String]?
        var lines: [Line]
        /// First build (its last number, 212 = 0.2.212) that reads every switch in `lines`; 0 = any; null = in no build yet.
        var min_build: Int?
        var say: String?
        var reason: String?
        var evidence: [String]?
    }
    private struct LogRuleTable: Decodable { var rules: [LogRule] }

    /// Get Help's log rules as auto-tune rules. Left out (with why): a fix in no build yet (min_build null), a rule
    /// only for endings auto-tune does not see ("stuck"), an id the built-in table has, and anything `validated` refuses.
    /// "stuck" is dropped from `when`; the card's reason is the first sentence of Get Help's plain `say`.
    static func logRules(from data: Data, taken: Set<String>) -> Loaded {
        guard let table = try? JSONDecoder().decode(LogRuleTable.self, from: data) else {
            return Loaded(rules: [], refused: ["the log-rules table is not valid JSON"])
        }
        var converted: [Rule] = [], refused: [String] = []
        for r in table.rules {
            guard let minBuild = r.min_build else { refused.append("\(r.id): its fix is in no build yet"); continue }
            let when = (r.when ?? ["crashed"]).filter(endingNames.contains)
            guard !when.isEmpty else { refused.append("\(r.id): only for endings auto-tune does not see"); continue }
            converted.append(Rule(id: r.id, when: when, all: r.all, none: r.none, lines: r.lines,
                                  fromBuild: minBuild > 0 ? "0.2.\(minBuild)" : nil, untilBuild: nil,
                                  reason: firstSentence(r.say) ?? r.reason ?? "",
                                  evidence: r.evidence ?? [], auto: nil, proof: r.proof ?? "line",
                                  notFor: r.not_for))
        }
        return validated(converted, taken: taken, refused: refused)
    }

    /// "A. B." -> "A."; nil for nil or empty.
    static func firstSentence(_ text: String?) -> String? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        if let r = t.range(of: ". ") { return String(t[..<r.lowerBound]) + "." }
        return t
    }

    // MARK: Builds

    /// "0.2.48" (also inside "Madeira Nightly 0.2.48" or "v0.2.48 (1)") as numbers; nil without one.
    static func build(_ text: String) -> [Int]? {
        guard let r = text.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return nil }
        return text[r].split(separator: ".").compactMap { Int($0) }
    }

    /// Whether the rule is for this build. A rule with bounds is skipped when the build is unknown.
    static func fits(_ rule: Rule, build current: String) -> Bool {
        guard rule.fromBuild != nil || rule.untilBuild != nil else { return true }
        guard let now = build(current) else { return false }
        if let f = rule.fromBuild.flatMap(build), now.lexicographicallyPrecedes(f) { return false }
        if let u = rule.untilBuild.flatMap(build), u.lexicographicallyPrecedes(now) { return false }
        return true
    }

    // MARK: Scanning a run's log

    /// Which of the rules' patterns showed up in one run's log. Feed it line by line.
    struct Scan {
        private let patterns: [String]
        private let compiled: [NSRegularExpression]
        private(set) var hit: Set<String> = []
        private(set) var lines = 0

        init(rules: [Rule]) {
            var unique: [String] = []
            for rule in rules { for p in rule.all + (rule.none ?? []) where !unique.contains(p) { unique.append(p) } }
            var kept: [String] = [], compiled: [NSRegularExpression] = []
            for p in unique { if let rx = try? NSRegularExpression(pattern: p) { kept.append(p); compiled.append(rx) } }
            patterns = kept; self.compiled = compiled
        }

        mutating func feed(_ line: some StringProtocol) {
            lines += 1
            guard hit.count < patterns.count else { return }
            let s = String(line)
            let range = NSRange(s.startIndex..., in: s)
            for (i, rx) in compiled.enumerated() where !hit.contains(patterns[i]) {
                if rx.firstMatch(in: s, options: [], range: range) != nil { hit.insert(patterns[i]) }
            }
        }

        /// Every `all` line seen and no `none` line.
        func shows(_ rule: Rule) -> Bool {
            rule.all.allSatisfy(hit.contains) && !(rule.none ?? []).contains(where: hit.contains)
        }

        /// The rule's sign: every `all` line seen (whatever `none` says). The verdict asks this.
        func showsSign(_ rule: Rule) -> Bool { rule.all.allSatisfy(hit.contains) }
    }

    /// The most a scan reads: the last 4 MB of the run.
    static let scanCap = 4 << 20
    /// And, for a run longer than that, its first 256 KB.
    static let headCap = 256 << 10

    /// Reads the run's part of a log: from `offset` to the end, only the last `cap` bytes of it.
    /// A first line cut by the cap is skipped. An offset past the end indicates another file.
    static func scan(fileAt url: URL, from offset: UInt64, rules: [Rule], cap: Int = scanCap, through limit: UInt64? = nil) -> Scan? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard cap > 0, let size = try? handle.seekToEnd() else { return nil }
        let end = limit ?? size
        guard end <= size else { return nil }
        // An offset past the end belongs to another file (the log rotated again): read nothing.
        guard offset <= end else { return nil }
        let runStart = offset
        var start = offset
        var cut = false
        if end - start > UInt64(cap) {
            start = end - UInt64(cap)
            // Cut inside a line, unless the byte before the cut ends one.
            if (try? handle.seek(toOffset: start - 1)) != nil, let before = try? handle.read(upToCount: 1) { cut = before.first != 0x0A }
            else { cut = true }
        }
        var scan = Scan(rules: rules)
        if start == end { return scan }   // nothing written since the run began
        // A long run: its first 256 KB too, where the start-up lines are (for example MADEIRA_FEX_AVX=1),
        // up to its last whole line and never past where the tail begins.
        if start > runStart, (try? handle.seek(toOffset: runStart)) != nil,
           let head = try? handle.read(upToCount: Int(min(UInt64(headCap), start - runStart))),
           let lastNL = head.lastIndex(of: 0x0A) {
            for raw in head[..<lastNL].split(separator: 0x0A) {
                var line = String(decoding: raw, as: UTF8.self)
                if line.hasSuffix("\r") { line.removeLast() }
                if !line.isEmpty { scan.feed(line) }
            }
        }
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.read(upToCount: Int(end - start)) else { return nil }
        var first = true
        for raw in data.split(separator: 0x0A, omittingEmptySubsequences: false) {
            defer { first = false }
            if first && cut { continue }
            var line = String(decoding: raw, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty { continue }
            scan.feed(line)
        }
        return scan
    }

    // MARK: Choosing a rule

    /// The first rule (table order) for this run that is still worth a try: the ending fits, the log
    /// shows it, it is for this build, it was not tried for this game before, and none of its keys is
    /// set already, by the player or by Get Help.
    /// (auto-fix-log-rules) Also skipped: a rule for a game whose `title` holds a `notFor` word, and a rule whose
    /// every line (key and value) was in a rule this game tried already (two tables can hold the same fix).
    static func pick(_ rules: [Rule], scan: Scan, ending: Ending, build: String,
                     config: [String: String], getHelpKeys: Set<String>, tried: Set<String>, title: String = "") -> Rule? {
        let triedLines = Set(rules.filter { tried.contains($0.id) }.flatMap { $0.lines.map { $0.key + "=" + $0.value } })
        let game = title.lowercased()
        return rules.first { rule in
            rule.auto != true && rule.when.contains(ending.rawValue) && !tried.contains(rule.id) && fits(rule, build: build)
                && scan.shows(rule)
                && !rule.lines.contains { config[$0.key] != nil || getHelpKeys.contains($0.key) }
                && !(rule.notFor ?? []).contains { !$0.isEmpty && game.contains($0.lowercased()) }
                && !rule.lines.allSatisfy { triedLines.contains($0.key + "=" + $0.value) }
        }
    }

    // MARK: Per-game state and the verdict

    /// Beside the game's config (<hash>.auto-tune.json).
    struct State: Codable, Equatable {
        /// Found after a run, waiting for the player's "Try it next start" (the card, step 3).
        var offer: String?
        var offerAt: Date?
        /// Applied and waiting to be judged by the next run(s).
        var trial: Trial?
        /// Rules this game tried that came out again: never offered again for it.
        var tried: [String] = []
        /// Rules that stayed.
        var kept: [String] = []
        var keptJITKeys: [String]?
        /// (auto-fix) The rule the last failed run fitted. A rule is offered when the next failed run fits it again
        /// ("died the same way twice"); a run that played clears it.
        var seen: String?

        struct Trial: Codable, Equatable {
            var rule: String
            var appliedAt: Date
            /// Runs since Apply too short to judge.
            var unclear: Int = 0
            /// A partial JIT trial owns only the missing lines it actually wrote.
            var appliedKeys: [String]?

            init(rule: String, appliedAt: Date, unclear: Int = 0) { self.rule = rule; self.appliedAt = appliedAt; self.unclear = unclear }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                rule = try c.decode(String.self, forKey: .rule)
                appliedAt = try c.decode(Date.self, forKey: .appliedAt)
                unclear = try c.decodeIfPresent(Int.self, forKey: .unclear) ?? 0
                appliedKeys = try c.decodeIfPresent([String].self, forKey: .appliedKeys)
            }
        }

        init() {}
        /// Missing fields (a file from an older or newer build) read as empty, so the tried list is never lost.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            offer = try? c.decodeIfPresent(String.self, forKey: .offer)
            offerAt = try? c.decodeIfPresent(Date.self, forKey: .offerAt)
            trial = try? c.decodeIfPresent(Trial.self, forKey: .trial)
            tried = (try? c.decodeIfPresent([String].self, forKey: .tried)) ?? []
            kept = (try? c.decodeIfPresent([String].self, forKey: .kept)) ?? []
            keptJITKeys = try? c.decodeIfPresent([String].self, forKey: .keptJITKeys)
            seen = try? c.decodeIfPresent(String.self, forKey: .seen)
        }
    }

    enum Verdict: Equatable {
        /// The game played and the sign is gone: the lines stay.
        case keep
        /// The lines come out again, and why.
        case takeOut(String)
        /// Not enough of a run to judge; ask the next one.
        case wait
    }

    /// A run that counts as "it played": a window showed and it ran this long.
    static let playedSeconds: Double = 60
    /// Short runs in a row before the trial ends without a clear result.
    static let unclearRuns = 3

    /// Judges a trial by the run that just ended (one that started after the Apply).
    static func verdict(_ trial: State.Trial, rule: Rule?, ending: Ending, seconds: Double, windowShown: Bool, scan: Scan?) -> Verdict {
        guard let rule else { return .takeOut("the rule is not in this build's table any more") }
        switch ending {
        case .crashed: return .takeOut("the game still stopped by itself")
        case .killed: return .takeOut("Madeira closed again while the game ran")
        case .played: break
        }
        if let scan, scan.showsSign(rule) { return .takeOut("the same log lines came back") }
        if windowShown && seconds >= playedSeconds { return .keep }
        return trial.unclear + 1 >= unclearRuns ? .takeOut("\(unclearRuns) short runs gave no clear result") : .wait
    }
}
