// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
#if canImport(UIKit)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
#endif

/// Single-pass streaming analyzer for Madeira session logs.
///
/// Session logs routinely grow to tens of MB. Like `LogSummary`, `LogAnalyzer`
/// reads the file in 1 MB chunks and extracts performance, FrameGen, thermal,
/// memory, stall, emulation-anomaly and crash facts in one pass, then distills
/// them into actionable health findings and a shareable checkup report.
enum LogAnalyzer {

    // MARK: - Report Model

    enum HealthGrade: String, Sendable, Equatable {
        case healthy
        case caution
        case critical
        case noSession

        var title: String {
            switch self {
            case .healthy: return L("Healthy session")
            case .caution: return L("Needs attention")
            case .critical: return L("Issues detected")
            case .noSession: return L("No game session found")
            }
        }
    }

    enum Severity: Int, Comparable, Sendable {
        case critical = 0
        case warning = 1
        case info = 2
        case good = 3

        static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }

        var tag: String {
            switch self {
            case .critical: return "CRITICAL"
            case .warning: return "WARNING"
            case .info: return "INFO"
            case .good: return "OK"
            }
        }
    }

    struct Finding: Identifiable, Sendable, Equatable {
        let id: String
        let severity: Severity
        let title: String
        let detail: String
        let suggestion: String?
    }

    enum ThermalLevel: Int, Comparable, Sendable {
        case unknown = -1
        case nominal = 0
        case fair = 1
        case serious = 2
        case critical = 3

        static func < (lhs: ThermalLevel, rhs: ThermalLevel) -> Bool { lhs.rawValue < rhs.rawValue }

        static func parse(_ raw: String) -> ThermalLevel {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "nominal": return .nominal
            case "fair": return .fair
            case "serious": return .serious
            case "critical": return .critical
            default: return .unknown
            }
        }

        var localizedName: String {
            switch self {
            case .unknown: return L("Not logged")
            case .nominal: return L("Nominal")
            case .fair: return L("Fair")
            case .serious: return L("Serious")
            case .critical: return L("Critical")
            }
        }

        var rawLabel: String {
            switch self {
            case .unknown: return "unknown"
            case .nominal: return "nominal"
            case .fair: return "fair"
            case .serious: return "serious"
            case .critical: return "critical"
            }
        }
    }

    struct ThermalEvent: Identifiable, Sendable, Equatable {
        let id: Int
        let time: String?
        let level: ThermalLevel
        let detail: String
    }

    struct SceneBucket: Identifiable, Sendable, Equatable {
        enum Kind: String, Sendable {
            case menu
            case light
            case medium
            case heavy

            var title: String {
                switch self {
                case .menu: return L("Menu / HUD (<400 draws)")
                case .light: return L("Light scene (400-1.1k draws)")
                case .medium: return L("Medium scene (1.1k-2k draws)")
                case .heavy: return L("Heavy scene (2k+ draws)")
                }
            }
        }

        var id: String { kind.rawValue }
        let kind: Kind
        let samples: Int
        let avgFPS: Double
        let avgGPUMs: Double
        let avgBusyPct: Double
    }

    struct PerformanceSummary: Sendable, Equatable {
        let totalWindows: Int
        let gameplayWindows: Int
        let usedLightFallback: Bool
        let avgFPS: Double
        let medianFPS: Double
        let p10FPS: Double
        let minFPS: Double
        let maxFPS: Double
        let avgGPUBusyPct: Double
        let avgGPUMsPerFrame: Double
        let peakGPUMsPerFrame: Double
        let earlyAvgGPUMs: Double?
        let lateAvgGPUMs: Double?
        let earlyAvgFPS: Double?
        let lateAvgFPS: Double?
        let earlyGPUMsPerKDraws: Double?
        let lateGPUMsPerKDraws: Double?
        let maxReadbackWaitMs: Double
        let avgDrawsPerFrame: Double
        let buckets: [SceneBucket]

        var inferredThermalSlowdown: Bool {
            guard gameplayWindows >= 12,
                  let earlyMs = earlyAvgGPUMs, let lateMs = lateAvgGPUMs,
                  earlyMs > 0.5, lateMs >= 10.0, lateMs >= earlyMs * 1.35 else { return false }
            if let earlyNorm = earlyGPUMsPerKDraws, let lateNorm = lateGPUMsPerKDraws, earlyNorm > 0.1 {
                return lateNorm >= earlyNorm * 1.35
            }
            return lateMs >= earlyMs * 1.45
        }
    }

    struct FrameGenSummary: Sendable, Equatable {
        enum Mode: String, Sendable {
            case off
            case adaptive
            case metalfx2x
            case vt2x
            case vtAdaptive
            case auto

            var isAdaptive: Bool {
                self == .adaptive || self == .vtAdaptive || self == .auto
            }

            var isVT: Bool {
                self == .vt2x || self == .vtAdaptive || self == .auto
            }

            var title: String {
                switch self {
                case .off: return L("Off")
                case .adaptive: return L("Adaptive (120 Hz)")
                case .metalfx2x: return L("MetalFX 2x")
                case .vt2x: return L("AI 2× (ANE)")
                case .vtAdaptive: return L("AI Adaptive 120Hz (ANE)")
                case .auto: return L("Smart Auto 120Hz")
                }
            }
        }

        let mode: Mode
        let samples: Int
        let inputSize: String?
        let outputSize: String?
        let deferredUpscale: Bool?
        let panelHz: Int?
        let totalReal: UInt64
        let totalFrames: UInt64
        let totalShown: UInt64
        let totalGenerated: UInt64
        let effectiveMultiplier: Double?
        let estimatedDisplayFPS: Double?
        let avgLagMs: Double?
        let maxLagMs: Double?
        let maxWaitMs: Double
        let avgGPUMs: Double?
        let avgDisplayGPUMs: Double?
        let avgVTMs: Double?
        let vtLoadMs: Double?
        let avgDispHz: Double?
        let clamped: UInt64
        let dropped: UInt64
        let sceneCuts: UInt64
        let noDraw: UInt64
        let hiBypass: UInt64
        let dispSkipped: UInt64
        let paceSkipped: UInt64
        let paceEverEnabled: Bool
        let lastPaceEnabled: Bool?
    }

    struct VRRSummary: Sendable, Equatable {
        enum Mode: Int, Sendable {
            case off = 0
            case auto = 1
            case balanced = 2
            case performance = 3

            var title: String {
                switch self {
                case .off: return L("Off")
                case .auto: return L("Smart Auto")
                case .balanced: return L("Balanced (85%)")
                case .performance: return L("Performance (75%)")
                }
            }
        }

        let mode: Mode
        let samples: Int
        let lastRatePct: Int
        let minRatePct: Int
        let totalPasses: UInt64
        let totalSkipped: UInt64
        let avgResolveMs: Double?
        let switches: UInt64
        let topSkipReason: String?
    }

    struct ThermalSummary: Sendable, Equatable {
        let initialState: ThermalLevel
        let peakState: ThermalLevel
        let transitions: [ThermalEvent]
        let thermalCapTriggered: Bool
        let lowPowerEverOn: Bool
        let sawRuntimeThermal: Bool
    }

    struct MemorySummary: Sendable, Equatable {
        let footprintSamples: Int
        let peakPhysMB: Int
        let peakInternalMB: Int
        let peakCompressedMB: Int
        let avgCompressedMB: Int
        let peakExternalMB: Int
        let lastPhysMB: Int
        let lastCompressedMB: Int
        let lookupCachePeakMB: Int
        let lookupCachePeakThreads: Int
        let jitPoolMB: Int?
        let jitPoolWantedMB: Int?
        let jitPoolPeakMB: Int?
        let jitPoolTotalMB: Int?
        let jitPoolExhausted: Int
        let jitPoolSmall: Bool
    }

    struct HardError: Identifiable, Sendable, Equatable {
        let id: String
        let status: String
        let message: String
        let module: String?
    }

    struct AnomalySummary: Sendable, Equatable {
        let promoteSamples: Int
        let avgPromoteHz: Double?
        let maxPromoteGapMs: Double
        let maxPromoteGapTime: String?
        let promoteGapsOver100ms: Int
        let gameStallCount: Int
        let maxGameStallSec: Double
        let vu2MaxPerThread: UInt64
        let vu2TotalSum: UInt64
        let vu2Threads: Int
        let emulatedStoresMax: UInt64
        let smcWritesMax: UInt64
        let rtcsSeenMax: UInt64
        let unalignedBackpatchMax: UInt64
        let hardErrors: [HardError]
    }

    struct StabilitySummary: Sendable, Equatable {
        let sawSession: Bool
        let crashes: [String]
        let helperCrashes: [String]
        let unhandled: [String]
        let missingDLLs: [String]
        let harmlessMissingCount: Int
        let oomDLLs: [String]
        let exitReport: String?
        let execRefused: Bool
        let poolAllocationFailed: Bool
        let guestWindowFailed: Bool
        let handedToSteam: Bool
        let startProgramFailed: String?
        let dockFailure: String?
        let forceClosed: Bool
        let processExits: [String]
    }

    struct Report: Sendable, Equatable {
        let fileName: String
        let fileSizeBytes: UInt64
        let lineCount: Int
        let analyzedAt: Date
        let buildVersion: String?
        let gameName: String?
        let firstTime: String?
        let lastTime: String?
        let deviceModel: String?
        let deviceOS: String?
        let deviceRAMMB: Int?
        let deviceAvailableRAMMB: Int?
        let deviceCores: Int?
        let panelMaxHz: Int?
        let renderResolution: String?
        let displayMode: String?
        let upscalerSummary: String?
        let grade: HealthGrade
        let findings: [Finding]
        let performance: PerformanceSummary?
        let frameGen: FrameGenSummary?
        let vrr: VRRSummary?
        let thermal: ThermalSummary
        let memory: MemorySummary
        let anomalies: AnomalySummary
        let stability: StabilitySummary

        var hasPerformanceOrTelemetry: Bool {
            performance != nil || frameGen != nil || vrr != nil || memory.footprintSamples > 0
                || thermal.peakState != .unknown || anomalies.promoteSamples > 0
        }

        var timeSpanText: String? {
            switch (firstTime, lastTime) {
            case let (a?, b?) where a != b: return "\(a) – \(b)"
            case let (a?, _): return a
            case let (_, b?): return b
            default: return nil
            }
        }

        var exportText: String {
            var lines: [String] = []
            lines.append("=== " + L("Madeira Log Health Checkup") + " ===")
            lines.append(LF("Log file: %@ (%@)", fileName, LogAnalyzer.formatBytes(fileSizeBytes)))
            if let buildVersion { lines.append(LF("Build: %@", buildVersion)) }
            if let gameName { lines.append(LF("Game: %@", gameName)) }
            if let span = timeSpanText { lines.append(LF("Time span: %@", span)) }
            if let model = deviceModel {
                var dev = model
                if let ram = deviceRAMMB { dev += " · \(ram) MB RAM" }
                if let cores = deviceCores { dev += " · \(cores) cores" }
                if let hz = panelMaxHz { dev += " · \(hz) Hz" }
                lines.append(LF("Device: %@", dev))
            }
            if let res = renderResolution {
                let extra = upscalerSummary.map { " · \($0)" } ?? ""
                lines.append(LF("Display: %@", res + extra))
            } else if let up = upscalerSummary {
                lines.append(LF("Display: %@", up))
            }
            lines.append(LF("Verdict: %@", grade.title))

            lines.append("")
            lines.append("## " + L("Findings & Recommendations"))
            if findings.isEmpty {
                lines.append("- " + L("No notable issues detected in this log."))
            } else {
                for f in findings {
                    lines.append("- [\(f.severity.tag)] \(f.title): \(f.detail)")
                    if let suggestion = f.suggestion {
                        lines.append("  -> \(suggestion)")
                    }
                }
            }

            if let perf = performance {
                lines.append("")
                lines.append("## " + L("Performance"))
                lines.append(String(
                    format: "FPS: avg %.1f | median %.1f | P10 %.1f | min %.1f | max %.1f (%d gameplay windows)",
                    perf.avgFPS, perf.medianFPS, perf.p10FPS, perf.minFPS, perf.maxFPS, perf.gameplayWindows
                ))
                lines.append(String(
                    format: "GPU: busy %.0f%% | avg %.1f ms/frame | peak %.1f ms/frame | avg %.0f draws/frame",
                    perf.avgGPUBusyPct, perf.avgGPUMsPerFrame, perf.peakGPUMsPerFrame, perf.avgDrawsPerFrame
                ))
                if let eMs = perf.earlyAvgGPUMs, let lMs = perf.lateAvgGPUMs,
                   let eFps = perf.earlyAvgFPS, let lFps = perf.lateAvgFPS {
                    lines.append(String(
                        format: "Session trend (early -> late): %.1f -> %.1f fps | GPU %.1f -> %.1f ms/frame",
                        eFps, lFps, eMs, lMs
                    ))
                }
                if perf.maxReadbackWaitMs >= 0.5 {
                    lines.append(String(format: "Max readback Map wait: %.1f ms/frame", perf.maxReadbackWaitMs))
                }
                for b in perf.buckets {
                    lines.append(String(
                        format: "  %@: %d windows, avg %.1f fps, GPU %.1f ms (%.0f%%)",
                        b.kind.title, b.samples, b.avgFPS, b.avgGPUMs, b.avgBusyPct
                    ))
                }
            }

            if let fg = frameGen {
                lines.append("")
                lines.append("## " + L("Frame generation"))
                var modeLine = fg.mode.title
                if let inS = fg.inputSize, let outS = fg.outputSize { modeLine += " (\(inS) -> \(outS))" }
                if let defUp = fg.deferredUpscale { modeLine += defUp ? " · deferred_up=1" : " · deferred_up=0" }
                if let pace = fg.lastPaceEnabled { modeLine += pace ? " · pace=1" : " · pace=0" }
                lines.append(modeLine)
                if let mult = fg.effectiveMultiplier {
                    var rate = String(format: "Effective multiplier: %.2fx", mult)
                    if let est = fg.estimatedDisplayFPS { rate += String(format: " (est. %.0f FPS output)", est) }
                    lines.append(rate)
                }
                var timing: [String] = []
                if let lag = fg.avgLagMs { timing.append(String(format: "avg lag %.1f ms", lag)) }
                timing.append(String(format: "max wait %.1f ms", fg.maxWaitMs))
                if let vt = fg.avgVTMs { timing.append(String(format: "vt %.1f ms", vt)) }
                if let dgpu = fg.avgDisplayGPUMs { timing.append(String(format: "dgpu %.1f ms", dgpu)) }
                if let gpu = fg.avgGPUMs { timing.append(String(format: "gpu %.1f ms", gpu)) }
                if let dh = fg.avgDispHz { timing.append(String(format: "disp %.1f Hz", dh)) }
                lines.append(timing.joined(separator: " | "))
                if fg.mode.isAdaptive {
                    lines.append("Counters: real=\(fg.totalReal) shown=\(fg.totalShown) hi_bypass=\(fg.hiBypass) clamp=\(fg.clamped) drop=\(fg.dropped) dskip=\(fg.dispSkipped) pskip=\(fg.paceSkipped)")
                } else {
                    lines.append("Counters: generated=\(fg.totalGenerated) frames=\(fg.totalFrames) drop=\(fg.dropped) scenecut=\(fg.sceneCuts) nodraw=\(fg.noDraw)")
                }
            }

            if let vrr {
                lines.append("")
                lines.append("## " + L("Dynamic rendering rate (VRR)"))
                var modeLine = "\(vrr.mode.title) (rate \(vrr.lastRatePct)%, min \(vrr.minRatePct)%)"
                if let rMs = vrr.avgResolveMs {
                    modeLine += String(format: " · resolve %.2f ms", rMs)
                }
                lines.append(modeLine)
                var counterLine = "Counters: passes=\(vrr.totalPasses) skipped=\(vrr.totalSkipped) sw=\(vrr.switches)"
                if let topSkip = vrr.topSkipReason {
                    counterLine += " skip_top=\(topSkip)"
                }
                lines.append(counterLine)
            }

            lines.append("")
            lines.append("## " + L("Thermal"))
            lines.append(LF("Peak thermal: %@ (start: %@)", thermal.peakState.localizedName, thermal.initialState.localizedName))
            if thermal.lowPowerEverOn { lines.append("- " + L("Low Power Mode was active during this session.")) }
            if thermal.thermalCapTriggered { lines.append("- " + L("Automatic thermal FPS cap engaged.")) }
            for ev in thermal.transitions.prefix(15) {
                lines.append("  \(ev.time ?? "--:--:--") \(ev.detail)")
            }

            if memory.footprintSamples > 0 || memory.lookupCachePeakMB > 0 || memory.jitPoolMB != nil {
                lines.append("")
                lines.append("## " + L("Memory & JIT pool"))
                if memory.footprintSamples > 0 {
                    lines.append("Footprint: peak phys \(memory.peakPhysMB) MB | peak compressed \(memory.peakCompressedMB) MB (avg \(memory.avgCompressedMB) MB) | peak internal \(memory.peakInternalMB) MB | peak external \(memory.peakExternalMB) MB")
                }
                if memory.lookupCachePeakMB > 0 {
                    lines.append("FEX lookup cache: peak \(memory.lookupCachePeakMB) MB (\(memory.lookupCachePeakThreads) live threads)")
                }
                if let pool = memory.jitPoolMB {
                    var p = "JIT pool: \(pool) MB"
                    if let peak = memory.jitPoolPeakMB { p += ", peak \(peak) MB" }
                    if memory.jitPoolExhausted > 0 { p += ", EXHAUSTED \(memory.jitPoolExhausted)x" }
                    lines.append(p)
                }
            }

            if anomalies.promoteSamples > 0 || anomalies.gameStallCount > 0 || anomalies.vu2TotalSum > 0
                || anomalies.emulatedStoresMax > 0 || anomalies.smcWritesMax > 0
                || anomalies.rtcsSeenMax > 0 || !anomalies.hardErrors.isEmpty {
                lines.append("")
                lines.append("## " + L("Stalls & Emulation"))
                if let hz = anomalies.avgPromoteHz {
                    lines.append(String(
                        format: "DisplayLink: avg %.1f Hz | longest main-thread gap %.1f ms (%d gaps >= 100 ms)",
                        hz, anomalies.maxPromoteGapMs, anomalies.promoteGapsOver100ms
                    ))
                }
                if anomalies.gameStallCount > 0 {
                    lines.append(String(format: "Game present stalls: %dx (longest %.1f s)", anomalies.gameStallCount, anomalies.maxGameStallSec))
                }
                var emu: [String] = []
                if anomalies.vu2TotalSum > 0 { emu.append("VU2 unwinds=\(anomalies.vu2TotalSum)") }
                if anomalies.emulatedStoresMax > 0 { emu.append("emulated_stores=\(anomalies.emulatedStoresMax)") }
                if anomalies.smcWritesMax > 0 { emu.append("smc_writes=\(anomalies.smcWritesMax)") }
                if anomalies.rtcsSeenMax > 0 { emu.append("rtcs_seen=\(anomalies.rtcsSeenMax)") }
                if anomalies.unalignedBackpatchMax > 0 { emu.append("unaligned_backpatch=\(anomalies.unalignedBackpatchMax)") }
                if !emu.isEmpty { lines.append("Emulation counters: " + emu.joined(separator: ", ")) }
                for he in anomalies.hardErrors {
                    lines.append("Hard error \(he.status): \(he.message)" + (he.module.map { " (\($0))" } ?? ""))
                }
            }

            if !stability.crashes.isEmpty || !stability.helperCrashes.isEmpty || !stability.missingDLLs.isEmpty || !stability.oomDLLs.isEmpty || !stability.processExits.isEmpty {
                lines.append("")
                lines.append("## " + L("Stability & Errors"))
                for c in stability.crashes { lines.append("  Crash: \(c)") }
                for c in stability.helperCrashes { lines.append("  Helper crash: \(c)") }
                for d in stability.oomDLLs { lines.append("  OOM DLL: \(d)") }
                if !stability.missingDLLs.isEmpty {
                    lines.append("  Missing DLLs: " + stability.missingDLLs.prefix(10).joined(separator: ", "))
                }
                for e in stability.processExits.prefix(8) { lines.append("  Exit: \(e)") }
            }

            return lines.joined(separator: "\n") + "\n"
        }
    }

    // MARK: - Streaming Entry Points

    /// Streams `url` in 1 MB chunks and produces a complete health checkup report.
    static func analyze(fileAt url: URL) -> Report? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
        var reader = Reader(fileName: url.lastPathComponent, fileSizeBytes: fileSize)
        var carry = Data()
        var droppingLongLine = false
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            carry.append(chunk)
            var start = carry.startIndex
            while let nl = carry[start...].firstIndex(of: 0x0A) {
                if !droppingLongLine {
                    reader.feedBytes(carry[start..<nl])
                }
                droppingLongLine = false
                start = carry.index(after: nl)
            }
            carry = Data(carry[start...])
            if carry.count > 1 << 20 {
                carry.removeAll(keepingCapacity: true)
                droppingLongLine = true
            }
        }
        if !droppingLongLine && !carry.isEmpty {
            reader.feedBytes(carry[...])
        }
        return reader.finish()
    }

    static func analyze<S: Sequence>(lines: S, fileName: String = "memory.txt") -> Report where S.Element: StringProtocol {
        var bytes: UInt64 = 0
        var reader = Reader(fileName: fileName, fileSizeBytes: 0)
        for line in lines {
            let s = String(line)
            bytes += UInt64(s.utf8.count + 1)
            reader.feed(s)
        }
        reader.fileSizeBytes = bytes
        return reader.finish()
    }

    // MARK: - Single-Pass Reader

    private struct GPUPerfSample {
        let elapsedMs: Double
        let fps: Double
        let gpuBusyPct: Double
        let gpuMsPerFrame: Double
        let readbackMsPerFrame: Double
        let drawsPerFrame: Int?
    }

    struct Reader {
        let fileName: String
        var fileSizeBytes: UInt64
        private var lineCount = 0
        private var summary = LogSummary.Reader()
        private var firstTime: String?
        private var lastTime: String?

        // Metadata
        private var buildVersion: String?
        private var deviceModel: String?
        private var deviceOS: String?
        private var deviceRAMMB: Int?
        private var deviceAvailableRAMMB: Int?
        private var deviceCores: Int?
        private var panelMaxHz: Int?
        private var renderResolution: String?
        private var displayMode: String?
        private var upscalerScale: String?
        private var upscalerBackend: String?
        private var upscalerInOut: String?

        // GPU perf
        private var gpuSamples: [GPUPerfSample] = []

        // FrameGen accumulation across potential swapchain resets
        private var fgMode: FrameGenSummary.Mode = .off
        private var fgSamples = 0
        private var fgInputSize: String?
        private var fgOutputSize: String?
        private var fgDeferredUpscale: Bool?
        private var fgPanelHz: Int?
        private var fgLastFrames: UInt64 = 0
        private var fgLastReal: UInt64 = 0
        private var fgLastShown: UInt64 = 0
        private var fgLastGenerated: UInt64 = 0
        private var fgLastClamped: UInt64 = 0
        private var fgLastDropped: UInt64 = 0
        private var fgLastSceneCuts: UInt64 = 0
        private var fgLastNoDraw: UInt64 = 0
        private var fgLastHiBypass: UInt64 = 0
        private var fgLastDispSkipped: UInt64 = 0
        private var fgLastPaceSkipped: UInt64 = 0
        private var fgTotalFrames: UInt64 = 0
        private var fgTotalReal: UInt64 = 0
        private var fgTotalShown: UInt64 = 0
        private var fgTotalGenerated: UInt64 = 0
        private var fgTotalClamped: UInt64 = 0
        private var fgTotalDropped: UInt64 = 0
        private var fgTotalSceneCuts: UInt64 = 0
        private var fgTotalNoDraw: UInt64 = 0
        private var fgTotalHiBypass: UInt64 = 0
        private var fgTotalDispSkipped: UInt64 = 0
        private var fgTotalPaceSkipped: UInt64 = 0
        private var fgActiveRealDeltaSum: UInt64 = 0
        private var fgActiveShownDeltaSum: UInt64 = 0
        private var fgLagSum = 0.0
        private var fgLagCount = 0
        private var fgMaxLag = 0.0
        private var fgMaxWait = 0.0
        private var fgGPUSum = 0.0
        private var fgGPUCount = 0
        private var fgDispGPUSum = 0.0
        private var fgDispGPUCount = 0
        private var fgVTMsSum = 0.0
        private var fgVTMsCount = 0
        private var fgVTLoadMs: Double?
        private var fgDispHzSum = 0.0
        private var fgDispHzCount = 0

        // Hardware VRR telemetry accumulation
        private var vrrMode: VRRSummary.Mode = .off
        private var vrrSamples = 0
        private var vrrLastRatePct = 100
        private var vrrMinRatePct = 100
        private var vrrLastPasses: UInt64 = 0
        private var vrrLastSkipped: UInt64 = 0
        private var vrrLastSwitches: UInt64 = 0
        private var vrrTotalPasses: UInt64 = 0
        private var vrrTotalSkipped: UInt64 = 0
        private var vrrTotalSwitches: UInt64 = 0
        private var vrrSwitchLines: UInt64 = 0
        private var vrrSawAny = false
        private var vrrResolveMsSum = 0.0
        private var vrrResolveMsCount = 0
        private var vrrTopSkipReason: String?
        private var fgPaceEverEnabled = false
        private var fgLastPaceEnabled: Bool?

        // Thermal
        private var initialThermal: ThermalLevel = .unknown
        private var peakThermal: ThermalLevel = .unknown
        private var thermalTransitions: [ThermalEvent] = []
        private var thermalCapTriggered = false
        private var lowPowerEverOn = false
        private var sawRuntimeThermal = false

        // Memory
        private var footprintSamples = 0
        private var peakPhysMB = 0
        private var peakInternalMB = 0
        private var peakCompressedMB = 0
        private var sumCompressedMB = 0
        private var peakExternalMB = 0
        private var lastPhysMB = 0
        private var lastCompressedMB = 0
        private var lookupCachePeakMB = 0
        private var lookupCachePeakThreads = 0

        // Stalls & emulation
        private var promoteSamples = 0
        private var promoteHzSum = 0.0
        private var maxPromoteGapMs = 0.0
        private var maxPromoteGapTime: String?
        private var promoteGapsOver100ms = 0
        private var gameStallCount = 0
        private var gameStallResumedCount = 0
        private var maxGameStallSec = 0.0
        private var vu2PerThread: [String: UInt64] = [:]
        private var emulatedStoresMax: UInt64 = 0
        private var smcWritesMax: UInt64 = 0
        private var rtcsSeenMax: UInt64 = 0
        private var unalignedBackpatchMax: UInt64 = 0
        private var hardErrors: [HardError] = []

        init(fileName: String, fileSizeBytes: UInt64) {
            self.fileName = fileName
            self.fileSizeBytes = fileSizeBytes
        }

        /// Fast raw-byte path used by `analyze(fileAt:)`: avoids UTF-8 String
        /// decoding and ICU searches on unrelated trace spam lines.
        mutating func feedBytes(_ rawBytes: Data.SubSequence) {
            // Quick scan: if the line has no '[' (0x5B) and none of the rare
            // non-bracket prefixes, count it and skip decoding completely.
            let hasBracket = rawBytes.contains(0x5B)
            if !hasBracket {
                // Only decode if the line contains a byte pattern that could
                // match LogSummary or Spatial upscaling.
                if rawBytes.count < 10 {
                    lineCount += 1
                    return
                }
                let maybeInteresting = rawBytes.withUnsafeBytes { buf -> Bool in
                    guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                    let n = buf.count
                    // Check for ':err:process:', 'Unhandled ', 'JIT', 'Spatial upscaling:', 'Running full Wine', 'no hole fits'
                    for i in 0..<n {
                        let b = base[i]
                        if b == 0x55 /* U */ && i + 10 <= n && memcmp(base + i, "Unhandled ", 10) == 0 { return true }
                        if b == 0x4A /* J */ && i + 3 <= n && memcmp(base + i, "JIT", 3) == 0 { return true }
                        if b == 0x53 /* S */ && i + 18 <= n && memcmp(base + i, "Spatial upscaling:", 18) == 0 { return true }
                        if b == 0x52 /* R */ && i + 17 <= n && memcmp(base + i, "Running full Wine", 17) == 0 { return true }
                        if b == 0x6E /* n */ && i + 12 <= n && memcmp(base + i, "no hole fits", 12) == 0 { return true }
                        if b == 0x3A /* : */ && i + 13 <= n && memcmp(base + i, ":err:process:", 13) == 0 { return true }
                    }
                    return false
                }
                if !maybeInteresting {
                    lineCount += 1
                    return
                }
            }
            feed(String(decoding: rawBytes, as: UTF8.self))
        }

        private static func needsSummaryFeed(_ line: String) -> Bool {
            // Only forward lines that can match one of LogSummary.Reader's rules
            // so thousands of [xp]/[gpu-perf]/[footprint]/[rtcs] lines skip its 25 range scans.
            let markers = [
                "[WineProc]", "[session-log]", ":err:process:", "[srv-own]",
                "[dll-missing]", "Unhandled ", "[exec-recover]", "[redeliv]",
                "[dock-start-program]", "[exit-report]", "[frontend]",
                "[wow-window]", "[jit-pool]", "[dock-report]", "JIT pool",
                "SMALL JIT POOL", "no hole fits a ", "Running full Wine",
            ]
            for m in markers where line.range(of: m, options: .literal) != nil {
                return true
            }
            return false
        }

        mutating func feed(_ raw: String) {
            lineCount += 1
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if let t = LogSummary.timestamp(line) {
                if firstTime == nil { firstTime = t }
                lastTime = t
            }
            if Self.needsSummaryFeed(line) {
                summary.feed(line)
            }

            // Fast skip: every pattern we parse below contains '[' or 'Spatial upscaling:'.
            guard line.utf8.contains(0x5B) || line.range(of: "Spatial upscaling:", options: .literal) != nil else { return }

            if let r = line.range(of: "[build] ", options: .literal) {
                let v = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if !v.isEmpty { buildVersion = v }
            } else if line.range(of: "[device] ", options: .literal) != nil {
                parseDevice(line)
            } else if let r = line.range(of: "[display-shape] ", options: .literal) {
                let f = LogSummary.fields(String(line[r.upperBound...]))
                if let res = f["resolution"] { renderResolution = res }
                if let mode = f["mode"] { displayMode = mode }
            } else if let r = line.range(of: "Spatial upscaling: ", options: .literal) {
                let rest = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if let first = rest.split(separator: " ").first { upscalerScale = String(first) }
                if let b = LogAnalyzer.tokenAfter(rest, marker: "backend=", delimiters: [")", " ", ","]) {
                    upscalerBackend = b
                }
            } else if let r = line.range(of: "[fsr1] scaler ready ", options: .literal) {
                let rest = String(line[r.upperBound...])
                if let paren = rest.range(of: "(", options: .literal), let close = rest.range(of: ")", options: .literal, range: paren.upperBound..<rest.endIndex) {
                    upscalerBackend = String(rest[paren.upperBound..<close.lowerBound])
                }
                if let colon = rest.range(of: "): ", options: .literal) {
                    let after = rest[colon.upperBound...]
                    let end = after.range(of: " (", options: .literal)?.lowerBound ?? after.endIndex
                    upscalerInOut = String(after[..<end]).trimmingCharacters(in: .whitespaces)
                }
            } else if line.range(of: "[gpu-perf]", options: .literal) != nil {
                parseGPUPerf(line)
            } else if line.range(of: "[framegen]", options: .literal) != nil {
                parseFrameGen(line)
            } else if line.range(of: "[vrr]", options: .literal) != nil {
                parseVRR(line)
            } else if line.range(of: "[thermal]", options: .literal) != nil || line.range(of: "[thermal-cap]", options: .literal) != nil {
                parseThermal(line)
            } else if line.range(of: "[footprint]", options: .literal) != nil {
                parseFootprint(line)
            } else if line.range(of: "[lookup-cache]", options: .literal) != nil {
                parseLookupCache(line)
            } else if line.range(of: "[promote] link ran ", options: .literal) != nil {
                parsePromote(line)
            } else if line.range(of: "[game-stall]", options: .literal) != nil {
                parseGameStall(line)
            } else if line.range(of: "[VU2_RATE]", options: .literal) != nil {
                parseVU2(line)
            } else if line.range(of: "[fault-class]", options: .literal) != nil && line.range(of: "emulated stores so far", options: .literal) != nil {
                if let n = LogAnalyzer.uint64After(line, marker: "==== ") {
                    emulatedStoresMax = max(emulatedStoresMax, n)
                }
            } else if line.range(of: "[smc]", options: .literal) != nil && line.range(of: "self-modifying writes handled so far", options: .literal) != nil {
                parseSMC(line)
            } else if line.range(of: "[rtcs-cap]", options: .literal) != nil {
                parseRTCS(line)
            } else if line.range(of: "UNALIGNED-BACKPATCH #", options: .literal) != nil {
                if let n = LogAnalyzer.uint64After(line, marker: "UNALIGNED-BACKPATCH #") {
                    unalignedBackpatchMax = max(unalignedBackpatchMax, n)
                }
            } else if line.range(of: "[hard-error]", options: .literal) != nil {
                parseHardError(line)
            }
        }

        private mutating func parseDevice(_ line: String) {
            if let r = line.range(of: "[device] settings: ") {
                let fields = LogSummary.fields(String(line[r.upperBound...]))
                if let lp = fields["low-power"], lp == "1" { lowPowerEverOn = true }
                if let th = fields["thermal"] {
                    let level = ThermalLevel.parse(th)
                    if level != .unknown {
                        if initialThermal == .unknown { initialThermal = level }
                        peakThermal = max(peakThermal, level)
                    }
                }
                if let maxFps = fields["max-fps"].flatMap(Int.init) { panelMaxHz = maxFps }
                return
            }
            guard let r = line.range(of: "[device] model=") else { return }
            let rest = String(line[r.upperBound...])
            deviceModel = String(rest.prefix { $0 != " " })
            if let osStart = rest.range(of: "os="), let ramStart = rest.range(of: " ram=", range: osStart.upperBound..<rest.endIndex) {
                deviceOS = String(rest[osStart.upperBound..<ramStart.lowerBound])
            }
            if let ram = LogAnalyzer.intAfter(rest, marker: "ram=") { deviceRAMMB = ram }
            if let avail = LogAnalyzer.intAfter(rest, marker: "available=") { deviceAvailableRAMMB = avail }
            if let cores = LogAnalyzer.intAfter(rest, marker: "cores=") { deviceCores = cores }
        }

        private mutating func parseGPUPerf(_ line: String) {
            // err: [gpu-perf] ml1254 64 frames in 1231 ms (52.0 fps): GPU busy 942 ms = 76% (14.7 ms/frame), ... | readback Map waits 0.00/frame, 0.0 ms/frame ... | draws/frame 1733, ...
            guard let elapsedMs = LogAnalyzer.doubleAfter(line, marker: " frames in "),
                  let fps = LogAnalyzer.doubleAfter(line, marker: " ms ("),
                  let busyPct = LogAnalyzer.doubleAfter(line, marker: " = "),
                  let gpuMs = LogAnalyzer.doubleAfter(line, marker: "% (") else { return }
            var readbackMs = 0.0
            if let rb = line.range(of: "readback Map waits "),
               let comma = line.range(of: ", ", range: rb.upperBound..<line.endIndex),
               let val = LogAnalyzer.leadingDouble(line[comma.upperBound...]) {
                readbackMs = val
            }
            let draws = LogAnalyzer.intAfter(line, marker: "draws/frame ")
            gpuSamples.append(GPUPerfSample(
                elapsedMs: elapsedMs,
                fps: fps,
                gpuBusyPct: busyPct,
                gpuMsPerFrame: gpuMs,
                readbackMsPerFrame: readbackMs,
                drawsPerFrame: draws
            ))
        }

        private mutating func parseFrameGen(_ line: String) {
            guard let r = line.range(of: "[framegen] ") else { return }
            let body = String(line[r.upperBound...])
            if let loadMs = LogAnalyzer.doubleAfter(body, marker: "vt_load_ms="), loadMs > 0 {
                fgVTLoadMs = loadMs
            }
            let hasRealStats = body.contains(" real / ")
            let hasGenStats = body.contains(" generated / ")
            let isAdaptive = hasRealStats || (body.contains("adaptive=1") && body.contains(" / "))
            let is2x = !isAdaptive && hasGenStats
            guard isAdaptive || is2x else { return }

            let vtKind = LogAnalyzer.intAfter(body, marker: "vt=") ?? 0
            let isAuto = body.contains("auto=1")
            fgSamples += 1
            if isAuto {
                fgMode = .auto
            } else if isAdaptive {
                fgMode = vtKind == 2 ? .vtAdaptive : .adaptive
            } else {
                fgMode = vtKind == 1 ? .vt2x : .metalfx2x
            }

            let firstCounter = LogAnalyzer.leadingUInt64(body[...]) ?? 0
            let frames = LogAnalyzer.uint64After(body, marker: " / ") ?? 0
            let shown = LogAnalyzer.uint64After(body, marker: "shown=") ?? 0
            let clamp = LogAnalyzer.uint64After(body, marker: "clamp=") ?? 0
            let drop = LogAnalyzer.uint64After(body, marker: "drop=") ?? 0
            let scenecut = LogAnalyzer.uint64After(body, marker: "scenecut=") ?? 0
            let nodraw = LogAnalyzer.uint64After(body, marker: "nodraw=") ?? 0
            let hiBypass = LogAnalyzer.uint64After(body, marker: "hi_bypass=") ?? 0
            let dskip = LogAnalyzer.uint64After(body, marker: "dskip=") ?? 0
            let pskip = LogAnalyzer.uint64After(body, marker: "pskip=") ?? 0

            let reset = fgSamples > 1 && frames < fgLastFrames
            if reset {
                fgLastFrames = 0; fgLastReal = 0; fgLastShown = 0; fgLastGenerated = 0
                fgLastClamped = 0; fgLastDropped = 0; fgLastSceneCuts = 0; fgLastNoDraw = 0
                fgLastHiBypass = 0; fgLastDispSkipped = 0; fgLastPaceSkipped = 0
            }

            let dFrames = frames >= fgLastFrames ? frames - fgLastFrames : frames
            let dReal = isAdaptive ? (firstCounter >= fgLastReal ? firstCounter - fgLastReal : firstCounter) : 0
            let dGen = is2x ? (firstCounter >= fgLastGenerated ? firstCounter - fgLastGenerated : firstCounter) : 0
            let dShown = shown >= fgLastShown ? shown - fgLastShown : shown
            let dClamp = clamp >= fgLastClamped ? clamp - fgLastClamped : clamp
            let dDrop = drop >= fgLastDropped ? drop - fgLastDropped : drop
            let dCut = scenecut >= fgLastSceneCuts ? scenecut - fgLastSceneCuts : scenecut
            let dNoDraw = nodraw >= fgLastNoDraw ? nodraw - fgLastNoDraw : nodraw
            let dHiBypass = hiBypass >= fgLastHiBypass ? hiBypass - fgLastHiBypass : hiBypass
            let dDskip = dskip >= fgLastDispSkipped ? dskip - fgLastDispSkipped : dskip
            let dPskip = pskip >= fgLastPaceSkipped ? pskip - fgLastPaceSkipped : pskip

            fgTotalFrames += dFrames
            fgTotalReal += dReal
            fgTotalGenerated += dGen
            fgTotalShown += dShown
            fgTotalClamped += dClamp
            fgTotalDropped += dDrop
            fgTotalSceneCuts += dCut
            fgTotalNoDraw += dNoDraw
            fgTotalHiBypass += dHiBypass
            fgTotalDispSkipped += dDskip
            fgTotalPaceSkipped += dPskip

            // Track active (non-high-FPS-bypass) intervals for accurate gameplay multiplier.
            if isAdaptive && dReal >= 50 && dShown > 0 && dHiBypass * 2 < dReal {
                fgActiveRealDeltaSum += dReal
                fgActiveShownDeltaSum += dShown
            }

            fgLastFrames = frames
            if isAdaptive { fgLastReal = firstCounter } else { fgLastGenerated = firstCounter }
            fgLastShown = shown; fgLastClamped = clamp; fgLastDropped = drop
            fgLastSceneCuts = scenecut; fgLastNoDraw = nodraw; fgLastHiBypass = hiBypass
            fgLastDispSkipped = dskip; fgLastPaceSkipped = pskip

            if let inSize = LogAnalyzer.tokenAfter(body, marker: "in=", delimiters: [" ", ","]) { fgInputSize = inSize }
            if let outSize = LogAnalyzer.tokenAfter(body, marker: "out=", delimiters: [" ", ","]) { fgOutputSize = outSize }
            if let defUp = LogAnalyzer.intAfter(body, marker: "deferred_up=") { fgDeferredUpscale = defUp != 0 }
            if let panel = LogAnalyzer.intAfter(body, marker: "panel=") { fgPanelHz = panel }

            if let lag = LogAnalyzer.doubleAfter(body, marker: "lag="), lag > 0 {
                fgLagSum += lag
                fgLagCount += 1
                fgMaxLag = max(fgMaxLag, lag)
            }
            if let wait = LogAnalyzer.doubleAfter(body, marker: "wait=") {
                fgMaxWait = max(fgMaxWait, wait)
            }
            if let gpu = LogAnalyzer.doubleAfter(body, marker: " gpu="), gpu > 0 {
                fgGPUSum += gpu
                fgGPUCount += 1
            }
            if let dgpu = LogAnalyzer.doubleAfter(body, marker: "dgpu="), dgpu > 0 {
                fgDispGPUSum += dgpu
                fgDispGPUCount += 1
            }
            if let vtMs = LogAnalyzer.doubleAfter(body, marker: "vt_ms="), vtMs > 0 {
                fgVTMsSum += vtMs
                fgVTMsCount += 1
            }
            if let dispHz = LogAnalyzer.doubleAfter(body, marker: "disp_hz="), dispHz > 0 {
                fgDispHzSum += dispHz
                fgDispHzCount += 1
            }
            if let th = LogAnalyzer.tokenAfter(body, marker: "thermal=", delimiters: [" ", ","]) {
                let level = ThermalLevel.parse(th)
                if level != .unknown {
                    sawRuntimeThermal = true
                    if initialThermal == .unknown { initialThermal = level }
                    peakThermal = max(peakThermal, level)
                }
            }
            if let pace = LogAnalyzer.intAfter(body, marker: "pace=") {
                let active = pace != 0
                fgLastPaceEnabled = active
                if active { fgPaceEverEnabled = true }
            }
        }

        private mutating func parseThermal(_ line: String) {
            sawRuntimeThermal = true
            if line.range(of: "low-power=1", options: .literal) != nil { lowPowerEverOn = true }

            if let r = line.range(of: "[thermal] ") {
                let detail = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                var level = ThermalLevel.unknown
                if let startRange = detail.range(of: "session start: ") {
                    let word = String(detail[startRange.upperBound...].prefix { $0.isLetter })
                    level = ThermalLevel.parse(word)
                    if level != .unknown && initialThermal == .unknown { initialThermal = level }
                } else if let arrow = detail.range(of: "-> ") {
                    let word = String(detail[arrow.upperBound...].prefix { $0.isLetter })
                    level = ThermalLevel.parse(word)
                    if initialThermal == .unknown {
                        let before = detail[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                        let initLv = ThermalLevel.parse(before)
                        if initLv != .unknown { initialThermal = initLv }
                    }
                } else if let nowRange = detail.range(of: "now ") {
                    let word = String(detail[nowRange.upperBound...].prefix { $0.isLetter })
                    level = ThermalLevel.parse(word)
                }
                if level != .unknown { peakThermal = max(peakThermal, level) }
                appendThermalEvent(level: level, detail: detail)
            } else if let r = line.range(of: "[thermal-cap] ") {
                let detail = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                var level = ThermalLevel.unknown
                if detail.hasPrefix("critical:") {
                    level = .critical
                    thermalCapTriggered = true
                } else if detail.hasPrefix("serious:") {
                    level = .serious
                    thermalCapTriggered = true
                } else if detail.hasPrefix("nominal") {
                    level = .nominal
                }
                if level != .unknown { peakThermal = max(peakThermal, level) }
                if !detail.hasPrefix("on:") {
                    appendThermalEvent(level: level, detail: "[cap] " + detail)
                }
            }
        }

        private mutating func appendThermalEvent(level: ThermalLevel, detail: String) {
            guard thermalTransitions.count < 30 else { return }
            if let last = thermalTransitions.last, last.time == lastTime, last.level == level, last.detail == detail {
                return
            }
            thermalTransitions.append(ThermalEvent(id: thermalTransitions.count, time: lastTime, level: level, detail: detail))
        }

        private mutating func parseFootprint(_ line: String) {
            guard let phys = LogAnalyzer.intAfter(line, marker: "phys=") else { return }
            let peak = LogAnalyzer.intAfter(line, marker: "(peak ") ?? phys
            let internalMB = LogAnalyzer.intAfter(line, marker: "internal=") ?? 0
            let compressed = LogAnalyzer.intAfter(line, marker: "compressed=") ?? 0
            let external = LogAnalyzer.intAfter(line, marker: "external=") ?? 0

            footprintSamples += 1
            peakPhysMB = max(peakPhysMB, max(phys, peak))
            peakInternalMB = max(peakInternalMB, internalMB)
            peakCompressedMB = max(peakCompressedMB, compressed)
            sumCompressedMB += compressed
            peakExternalMB = max(peakExternalMB, external)
            lastPhysMB = phys
            lastCompressedMB = compressed
        }

        private mutating func parseLookupCache(_ line: String) {
            if let fleet = LogAnalyzer.intAfter(line, marker: "fleet_live=") {
                lookupCachePeakMB = max(lookupCachePeakMB, fleet)
            }
            if let live = LogAnalyzer.intAfter(line, marker: "live=") {
                lookupCachePeakThreads = max(lookupCachePeakThreads, live)
            }
        }

        private mutating func parsePromote(_ line: String) {
            guard let gap = LogAnalyzer.doubleAfter(line, marker: "longest gap ") else { return }
            promoteSamples += 1
            if let hz = LogAnalyzer.doubleAfter(line, marker: " = ") { promoteHzSum += hz }
            if gap > maxPromoteGapMs {
                maxPromoteGapMs = gap
                maxPromoteGapTime = lastTime
            }
            if gap >= 100.0 { promoteGapsOver100ms += 1 }
        }

        private mutating func parseGameStall(_ line: String) {
            if let sec = LogAnalyzer.doubleAfter(line, marker: " for ") {
                gameStallCount += 1
                maxGameStallSec = max(maxGameStallSec, sec)
            } else if let sec = LogAnalyzer.doubleAfter(line, marker: "resumed after ") {
                gameStallResumedCount += 1
                maxGameStallSec = max(maxGameStallSec, sec)
            }
        }

        private mutating func parseVU2(_ line: String) {
            guard let n = LogAnalyzer.uint64After(line, marker: "n=") else { return }
            let tid = LogSummary.threadID(line) ?? "global"
            vu2PerThread[tid] = max(vu2PerThread[tid] ?? 0, n)
        }

        private mutating func parseSMC(_ line: String) {
            guard let end = line.range(of: " self-modifying writes handled so far") else { return }
            let prefix = line[..<end.lowerBound]
            if let token = prefix.split(separator: " ").last, let val = UInt64(token) {
                smcWritesMax = max(smcWritesMax, val)
            }
        }

        private mutating func parseRTCS(_ line: String) {
            guard let seenRange = line.range(of: " seen,") else { return }
            let prefix = line[..<seenRange.lowerBound]
            if let paren = prefix.lastIndex(of: "(") {
                let token = prefix[prefix.index(after: paren)...].trimmingCharacters(in: .whitespaces)
                if let val = UInt64(token) { rtcsSeenMax = max(rtcsSeenMax, val) }
            }
        }

        private mutating func parseHardError(_ line: String) {
            guard let status = LogAnalyzer.tokenAfter(line, marker: "status=", delimiters: [" ", ","]) else { return }
            if let r = line.range(of: "param0=") {
                let msg = LogAnalyzer.stripOuterQuotes(String(line[r.upperBound...])).replacingOccurrences(of: "|", with: " ")
                let trimmed = String(msg.prefix(240))
                if hardErrors.count < 10 && !hardErrors.contains(where: { $0.status == status && $0.message == trimmed }) {
                    hardErrors.append(HardError(id: "\(status)-\(hardErrors.count)", status: status, message: trimmed, module: nil))
                }
            } else if let r = line.range(of: "param1=") {
                let mod = LogAnalyzer.stripOuterQuotes(String(line[r.upperBound...]))
                if let idx = hardErrors.lastIndex(where: { $0.status == status && $0.module == nil }) {
                    let old = hardErrors[idx]
                    hardErrors[idx] = HardError(id: old.id, status: old.status, message: old.message, module: mod)
                }
            }
        }

        // MARK: - Finalize Report & Findings

        func finish() -> Report {
            let facts = summary.facts
            let perf = buildPerformanceSummary()
            let fg = buildFrameGenSummary(performance: perf)
            let vrr = buildVRRSummary()
            let thermal = ThermalSummary(
                initialState: initialThermal,
                peakState: peakThermal,
                transitions: thermalTransitions,
                thermalCapTriggered: thermalCapTriggered,
                lowPowerEverOn: lowPowerEverOn,
                sawRuntimeThermal: sawRuntimeThermal
            )
            let memory = MemorySummary(
                footprintSamples: footprintSamples,
                peakPhysMB: peakPhysMB,
                peakInternalMB: peakInternalMB,
                peakCompressedMB: peakCompressedMB,
                avgCompressedMB: footprintSamples > 0 ? sumCompressedMB / footprintSamples : 0,
                peakExternalMB: peakExternalMB,
                lastPhysMB: lastPhysMB,
                lastCompressedMB: lastCompressedMB,
                lookupCachePeakMB: lookupCachePeakMB,
                lookupCachePeakThreads: lookupCachePeakThreads,
                jitPoolMB: facts.poolMB,
                jitPoolWantedMB: facts.poolWantedMB,
                jitPoolPeakMB: facts.poolPeak > 0 ? Int(LogSummary.mb(facts.poolPeak)) : nil,
                jitPoolTotalMB: facts.poolTotal > 0 ? Int(LogSummary.mb(facts.poolTotal)) : nil,
                jitPoolExhausted: facts.exhausted,
                jitPoolSmall: facts.smallPool
            )
            let vu2Values = Array(vu2PerThread.values)
            let anomalies = AnomalySummary(
                promoteSamples: promoteSamples,
                avgPromoteHz: promoteSamples > 0 ? promoteHzSum / Double(promoteSamples) : nil,
                maxPromoteGapMs: maxPromoteGapMs,
                maxPromoteGapTime: maxPromoteGapTime,
                promoteGapsOver100ms: promoteGapsOver100ms,
                gameStallCount: max(gameStallCount, gameStallResumedCount),
                maxGameStallSec: maxGameStallSec,
                vu2MaxPerThread: vu2Values.max() ?? 0,
                vu2TotalSum: vu2Values.reduce(0, +),
                vu2Threads: vu2PerThread.count,
                emulatedStoresMax: emulatedStoresMax,
                smcWritesMax: smcWritesMax,
                rtcsSeenMax: rtcsSeenMax,
                unalignedBackpatchMax: unalignedBackpatchMax,
                hardErrors: hardErrors
            )
            let stability = buildStabilitySummary(facts: facts)
            let upscalerSummary = buildUpscalerSummary()

            let findings = LogAnalyzer.buildFindings(
                deviceRAMMB: deviceRAMMB,
                performance: perf,
                frameGen: fg,
                vrr: vrr,
                thermal: thermal,
                memory: memory,
                anomalies: anomalies,
                stability: stability
            )

            let hasSession = stability.sawSession || perf != nil || fg != nil || vrr != nil || footprintSamples > 0
            let grade: HealthGrade
            if !hasSession {
                grade = .noSession
            } else if findings.contains(where: { $0.severity == .critical }) {
                grade = .critical
            } else if findings.contains(where: { $0.severity == .warning }) {
                grade = .caution
            } else {
                grade = .healthy
            }

            return Report(
                fileName: fileName,
                fileSizeBytes: fileSizeBytes,
                lineCount: lineCount,
                analyzedAt: Date(),
                buildVersion: buildVersion,
                gameName: facts.game,
                firstTime: firstTime ?? facts.firstTime,
                lastTime: lastTime ?? facts.lastTime,
                deviceModel: deviceModel,
                deviceOS: deviceOS,
                deviceRAMMB: deviceRAMMB,
                deviceAvailableRAMMB: deviceAvailableRAMMB,
                deviceCores: deviceCores,
                panelMaxHz: panelMaxHz ?? fgPanelHz,
                renderResolution: renderResolution,
                displayMode: displayMode,
                upscalerSummary: upscalerSummary,
                grade: grade,
                findings: findings,
                performance: perf,
                frameGen: fg,
                vrr: vrr,
                thermal: thermal,
                memory: memory,
                anomalies: anomalies,
                stability: stability
            )
        }

        private func buildUpscalerSummary() -> String? {
            var parts: [String] = []
            if let b = upscalerBackend {
                parts.append(b.lowercased() == "metalfx" ? "MetalFX" : b.uppercased())
            }
            if let scale = upscalerScale { parts.append(scale) }
            if let io = upscalerInOut { parts.append("(\(io))") }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }

        private func buildPerformanceSummary() -> PerformanceSummary? {
            guard !gpuSamples.isEmpty else { return nil }
            let nonStall = gpuSamples.filter { $0.elapsedMs < 3000.0 && $0.fps > 0.5 }
            guard !nonStall.isEmpty else { return nil }

            let heavyOrMedium = nonStall.filter { ($0.drawsPerFrame ?? 1000) >= 400 }
            let gameplay: [GPUPerfSample]
            let usedFallback: Bool
            if !heavyOrMedium.isEmpty {
                gameplay = heavyOrMedium
                usedFallback = false
            } else {
                let light = nonStall.filter { ($0.drawsPerFrame ?? 100) >= 10 }
                gameplay = light.isEmpty ? nonStall : light
                usedFallback = true
            }

            let sortedFPS = gameplay.map(\.fps).sorted()
            let avgFPS = sortedFPS.reduce(0, +) / Double(sortedFPS.count)
            let medianFPS = sortedFPS[sortedFPS.count / 2]
            let p10FPS = sortedFPS[max(0, Int(Double(sortedFPS.count - 1) * 0.10))]
            let minFPS = sortedFPS.first ?? 0
            let maxFPS = sortedFPS.last ?? 0
            let avgBusy = gameplay.map(\.gpuBusyPct).reduce(0, +) / Double(gameplay.count)
            let avgGPUMs = gameplay.map(\.gpuMsPerFrame).reduce(0, +) / Double(gameplay.count)
            let peakGPUMs = gameplay.map(\.gpuMsPerFrame).max() ?? 0
            let maxReadback = nonStall.map(\.readbackMsPerFrame).max() ?? 0
            let drawVals = gameplay.compactMap(\.drawsPerFrame)
            let avgDraws = drawVals.isEmpty ? 0.0 : Double(drawVals.reduce(0, +)) / Double(drawVals.count)

            var earlyGPUMs: Double?
            var lateGPUMs: Double?
            var earlyFPS: Double?
            var lateFPS: Double?
            var earlyNorm: Double?
            var lateNorm: Double?
            if gameplay.count >= 12 {
                let q = max(3, gameplay.count / 4)
                let firstQ = gameplay.prefix(q)
                let lastQ = gameplay.suffix(q)
                earlyGPUMs = firstQ.map(\.gpuMsPerFrame).reduce(0, +) / Double(firstQ.count)
                lateGPUMs = lastQ.map(\.gpuMsPerFrame).reduce(0, +) / Double(lastQ.count)
                earlyFPS = firstQ.map(\.fps).reduce(0, +) / Double(firstQ.count)
                lateFPS = lastQ.map(\.fps).reduce(0, +) / Double(lastQ.count)
                let earlyDraws = firstQ.compactMap(\.drawsPerFrame)
                let lateDraws = lastQ.compactMap(\.drawsPerFrame)
                if earlyDraws.count == firstQ.count && lateDraws.count == lastQ.count {
                    let eDrawAvg = Double(earlyDraws.reduce(0, +)) / Double(earlyDraws.count)
                    let lDrawAvg = Double(lateDraws.reduce(0, +)) / Double(lateDraws.count)
                    if eDrawAvg >= 200 && lDrawAvg >= 200 {
                        earlyNorm = (earlyGPUMs! / eDrawAvg) * 1000.0
                        lateNorm = (lateGPUMs! / lDrawAvg) * 1000.0
                    }
                }
            }

            var buckets: [SceneBucket] = []
            let withDraws = nonStall.filter { $0.drawsPerFrame != nil }
            if !withDraws.isEmpty {
                let defs: [(SceneBucket.Kind, (Int) -> Bool)] = [
                    (.menu, { $0 < 400 }),
                    (.light, { $0 >= 400 && $0 < 1100 }),
                    (.medium, { $0 >= 1100 && $0 < 2000 }),
                    (.heavy, { $0 >= 2000 }),
                ]
                for (kind, pred) in defs {
                    let group = withDraws.filter { pred($0.drawsPerFrame!) }
                    guard !group.isEmpty else { continue }
                    buckets.append(SceneBucket(
                        kind: kind,
                        samples: group.count,
                        avgFPS: group.map(\.fps).reduce(0, +) / Double(group.count),
                        avgGPUMs: group.map(\.gpuMsPerFrame).reduce(0, +) / Double(group.count),
                        avgBusyPct: group.map(\.gpuBusyPct).reduce(0, +) / Double(group.count)
                    ))
                }
            }

            return PerformanceSummary(
                totalWindows: gpuSamples.count,
                gameplayWindows: gameplay.count,
                usedLightFallback: usedFallback,
                avgFPS: avgFPS,
                medianFPS: medianFPS,
                p10FPS: p10FPS,
                minFPS: minFPS,
                maxFPS: maxFPS,
                avgGPUBusyPct: avgBusy,
                avgGPUMsPerFrame: avgGPUMs,
                peakGPUMsPerFrame: peakGPUMs,
                earlyAvgGPUMs: earlyGPUMs,
                lateAvgGPUMs: lateGPUMs,
                earlyAvgFPS: earlyFPS,
                lateAvgFPS: lateFPS,
                earlyGPUMsPerKDraws: earlyNorm,
                lateGPUMsPerKDraws: lateNorm,
                maxReadbackWaitMs: maxReadback,
                avgDrawsPerFrame: avgDraws,
                buckets: buckets
            )
        }

        private func buildFrameGenSummary(performance: PerformanceSummary?) -> FrameGenSummary? {
            guard fgSamples > 0 else { return nil }
            let mult: Double?
            switch fgMode {
            case .adaptive, .vtAdaptive, .auto:
                if fgActiveRealDeltaSum > 0 {
                    mult = Double(fgActiveShownDeltaSum) / Double(fgActiveRealDeltaSum)
                } else if fgTotalReal > 0 && fgTotalShown > 0 {
                    mult = Double(fgTotalShown) / Double(fgTotalReal)
                } else {
                    mult = nil
                }
            case .metalfx2x, .vt2x:
                mult = fgTotalFrames > 0 ? Double(fgTotalFrames + fgTotalGenerated) / Double(fgTotalFrames) : nil
            case .off:
                mult = nil
            }
            var estDisplay: Double?
            if let m = mult, let perf = performance {
                let raw = perf.avgFPS * m
                if let hz = fgPanelHz ?? panelMaxHz, hz > 0 {
                    estDisplay = min(raw, Double(hz))
                } else {
                    estDisplay = raw
                }
            }
            return FrameGenSummary(
                mode: fgMode,
                samples: fgSamples,
                inputSize: fgInputSize,
                outputSize: fgOutputSize,
                deferredUpscale: fgDeferredUpscale,
                panelHz: fgPanelHz,
                totalReal: fgTotalReal,
                totalFrames: fgTotalFrames,
                totalShown: fgTotalShown,
                totalGenerated: fgTotalGenerated,
                effectiveMultiplier: mult,
                estimatedDisplayFPS: estDisplay,
                avgLagMs: fgLagCount > 0 ? fgLagSum / Double(fgLagCount) : nil,
                maxLagMs: fgLagCount > 0 ? fgMaxLag : nil,
                maxWaitMs: fgMaxWait,
                avgGPUMs: fgGPUCount > 0 ? fgGPUSum / Double(fgGPUCount) : nil,
                avgDisplayGPUMs: fgDispGPUCount > 0 ? fgDispGPUSum / Double(fgDispGPUCount) : nil,
                avgVTMs: fgVTMsCount > 0 ? fgVTMsSum / Double(fgVTMsCount) : nil,
                vtLoadMs: fgVTLoadMs,
                avgDispHz: fgDispHzCount > 0 ? fgDispHzSum / Double(fgDispHzCount) : nil,
                clamped: fgTotalClamped,
                dropped: fgTotalDropped,
                sceneCuts: fgTotalSceneCuts,
                noDraw: fgTotalNoDraw,
                hiBypass: fgTotalHiBypass,
                dispSkipped: fgTotalDispSkipped,
                paceSkipped: fgTotalPaceSkipped,
                paceEverEnabled: fgPaceEverEnabled,
                lastPaceEnabled: fgLastPaceEnabled
            )
        }

        private mutating func parseVRR(_ line: String) {
            guard let r = line.range(of: "[vrr] ") else { return }
            let body = String(line[r.upperBound...])
            if let modeInt = LogAnalyzer.intAfter(body, marker: "mode="),
               let rate = LogAnalyzer.intAfter(body, marker: "rate=") {
                vrrSawAny = true
                vrrSamples += 1
                vrrMode = VRRSummary.Mode(rawValue: modeInt) ?? .off
                vrrLastRatePct = rate
                vrrMinRatePct = min(vrrMinRatePct, rate)

                let passes = LogAnalyzer.uint64After(body, marker: "passes=") ?? 0
                let skipped = LogAnalyzer.uint64After(body, marker: "skipped=") ?? 0
                let sw = LogAnalyzer.uint64After(body, marker: "sw=") ?? 0
                let reset = vrrSamples > 1 && (passes < vrrLastPasses || skipped < vrrLastSkipped)
                if reset {
                    vrrLastPasses = 0; vrrLastSkipped = 0; vrrLastSwitches = 0
                }
                vrrTotalPasses += passes >= vrrLastPasses ? passes - vrrLastPasses : passes
                vrrTotalSkipped += skipped >= vrrLastSkipped ? skipped - vrrLastSkipped : skipped
                vrrTotalSwitches += sw >= vrrLastSwitches ? sw - vrrLastSwitches : sw
                vrrLastPasses = passes
                vrrLastSkipped = skipped
                vrrLastSwitches = sw

                if let rMs = LogAnalyzer.doubleAfter(body, marker: "resolve_ms="), rMs >= 0,
                   (passes > 0 || rMs > 0) {
                    vrrResolveMsSum += rMs
                    vrrResolveMsCount += 1
                }
                if let topSkip = LogAnalyzer.tokenAfter(body, marker: "skip_top=", delimiters: [" ", ","]) {
                    vrrTopSkipReason = topSkip
                }
            } else if body.contains("auto switch "),
                      let arrow = body.range(of: " -> "),
                      let nextRate = LogAnalyzer.leadingInt(body[arrow.upperBound...]) {
                vrrSawAny = true
                vrrMode = .auto
                vrrLastRatePct = nextRate
                vrrMinRatePct = min(vrrMinRatePct, nextRate)
                vrrSwitchLines += 1
            }
        }

        private func buildVRRSummary() -> VRRSummary? {
            guard vrrSawAny else { return nil }
            return VRRSummary(
                mode: vrrMode,
                samples: max(vrrSamples, 1),
                lastRatePct: vrrLastRatePct,
                minRatePct: vrrMinRatePct,
                totalPasses: vrrTotalPasses,
                totalSkipped: vrrTotalSkipped,
                avgResolveMs: vrrResolveMsCount > 0 ? vrrResolveMsSum / Double(vrrResolveMsCount) : nil,
                switches: max(vrrTotalSwitches, vrrSwitchLines),
                topSkipReason: vrrTopSkipReason
            )
        }

        private func buildStabilitySummary(facts: LogSummary.Facts) -> StabilitySummary {
            var gameCrashes: [String] = []
            var helperCrashes: [String] = []
            for c in facts.crashes {
                let desc = "\(c.program ?? "Program"): \(c.what) @ \(c.address)"
                if let prog = c.program, LogSummary.helperPrograms.contains(prog.lowercased()) {
                    helperCrashes.append(desc)
                } else {
                    gameCrashes.append(desc)
                }
            }
            let oomDLLs = facts.missing.filter { $0.status == "c0000017" }.map {
                $0.name + ($0.program.map { " (\($0))" } ?? "")
            }
            let otherMissing = facts.missing.filter { $0.status != "c0000017" }.map {
                $0.name + ($0.status == "c000007b" ? " [arch]" : "")
            }
            let exits = facts.processes.compactMap { p -> String? in
                guard let code = p.exitCode else { return nil }
                let desc = code == 0 ? "0" : String(format: "0x%08X", code)
                return "\(p.image) (\(desc))"
            }
            return StabilitySummary(
                sawSession: facts.sawSession,
                crashes: gameCrashes,
                helperCrashes: helperCrashes,
                unhandled: facts.unhandled,
                missingDLLs: otherMissing,
                harmlessMissingCount: facts.harmlessMissing,
                oomDLLs: oomDLLs,
                exitReport: facts.exitReport,
                execRefused: facts.execRefused,
                poolAllocationFailed: facts.poolAllocationFailed,
                guestWindowFailed: facts.guestWindowFailed,
                handedToSteam: facts.handedToSteam,
                startProgramFailed: facts.startProgramFailed,
                dockFailure: LogSummary.dockWords(facts.dock),
                forceClosed: facts.forceClosed,
                processExits: exits
            )
        }
    }

    // MARK: - Diagnostic Findings Engine

    static func buildFindings(
        deviceRAMMB: Int?,
        performance: PerformanceSummary?,
        frameGen: FrameGenSummary?,
        vrr: VRRSummary?,
        thermal: ThermalSummary,
        memory: MemorySummary,
        anomalies: AnomalySummary,
        stability: StabilitySummary
    ) -> [Finding] {
        var out: [Finding] = []

        // 1. Critical launch / crash / memory failures
        if stability.poolAllocationFailed {
            out.append(Finding(
                id: "jit-pool-alloc-failed",
                severity: .critical,
                title: L("JIT pool allocation failed"),
                detail: L("Madeira could not allocate the JIT code pool, so Wine did not start."),
                suggestion: L("Close background apps, relaunch Madeira, or enable split JIT pool in settings.")
            ))
        }
        if stability.guestWindowFailed {
            out.append(Finding(
                id: "guest-window-failed",
                severity: .critical,
                title: L("32-bit guest window reservation failed"),
                detail: L("iPadOS did not provide a free 4 GB low address window for this 32-bit program."),
                suggestion: L("Fully close and reopen Madeira before starting the game.")
            ))
        }
        if memory.jitPoolExhausted > 0 {
            out.append(Finding(
                id: "jit-pool-exhausted",
                severity: .critical,
                title: L("JIT pool exhausted"),
                detail: LF("The JIT code pool ran out %@ time(s).", "\(memory.jitPoolExhausted)"),
                suggestion: L("Increase the JIT pool size or enable pool-split = 1 in Game details.")
            ))
        }
        if !stability.oomDLLs.isEmpty {
            out.append(Finding(
                id: "oom-dll",
                severity: .critical,
                title: L("Out of memory loading DLL"),
                detail: stability.oomDLLs.prefix(3).joined(separator: ", "),
                suggestion: L("Reduce game texture quality or check JIT pool size.")
            ))
        }
        if !stability.crashes.isEmpty {
            out.append(Finding(
                id: "crash",
                severity: .critical,
                title: L("Program crash recorded"),
                detail: stability.crashes.first ?? "",
                suggestion: L("Check Game details compatibility options (such as AVX/AVX2) or share the log for crash analysis.")
            ))
        }
        if !stability.helperCrashes.isEmpty {
            out.append(Finding(
                id: "helper-crash",
                severity: .info,
                title: L("Background helper process crashed"),
                detail: stability.helperCrashes.first ?? "",
                suggestion: L("A background helper (such as steamwebhelper) crashed; if gameplay continued normally this can usually be ignored.")
            ))
        }
        if stability.execRefused {
            out.append(Finding(
                id: "exec-refused",
                severity: .critical,
                title: L("iPadOS refused executable code"),
                detail: L("A second 32-bit program was started and iPadOS rejected mprotect(RX)."),
                suggestion: L("Pick the game's own executable directly in Game details > Steam > Steam starts.")
            ))
        }
        if let dockFailure = stability.dockFailure {
            out.append(Finding(
                id: "dock-failure",
                severity: .critical,
                title: L("Madeira Dock reported an error"),
                detail: dockFailure,
                suggestion: L("Verify Steam sign-in and Madeira Dock setup.")
            ))
        }
        if stability.handedToSteam {
            out.append(Finding(
                id: "handed-to-steam",
                severity: .warning,
                title: L("Game requires launching through Steam"),
                detail: L("The executable exited after asking Steam to launch it."),
                suggestion: L("Start this game with Madeira Dock in Game details > Steam.")
            ))
        }
        if let firstHE = anomalies.hardErrors.first {
            out.append(Finding(
                id: "hard-error",
                severity: .critical,
                title: L("Windows hard error dialog captured"),
                detail: "\(firstHE.status): \(firstHE.message)",
                suggestion: L("This often indicates anti-cheat, API hook or missing runtime incompatibility.")
            ))
        }

        // 2. Thermal health
        if thermal.peakState == .critical {
            out.append(Finding(
                id: "thermal-critical",
                severity: .critical,
                title: L("Critical thermal throttling"),
                detail: L("Device thermal state reached Critical, severely cutting CPU and GPU clocks."),
                suggestion: L("Let the device cool down, cap FPS to 40-60, or lower render resolution.")
            ))
        } else if thermal.peakState == .serious || thermal.thermalCapTriggered {
            out.append(Finding(
                id: "thermal-serious",
                severity: .warning,
                title: L("Thermal throttling detected"),
                detail: L("Device thermal state reached Serious during gameplay, reducing sustained clocks."),
                suggestion: L("Lower render resolution, cap FPS to 60, or use active cooling; adaptive pace auto-engages in Serious state.")
            ))
        } else if let perf = performance, perf.inferredThermalSlowdown,
                  let eMs = perf.earlyAvgGPUMs, let lMs = perf.lateAvgGPUMs {
            out.append(Finding(
                id: "thermal-inferred",
                severity: .warning,
                title: L("Likely mid-session thermal slowdown"),
                detail: LF("GPU frame time rose from %@ ms early to %@ ms late even at similar draw complexity.",
                           String(format: "%.1f", eMs), String(format: "%.1f", lMs)),
                suggestion: L("Sustained heat likely lowered GPU clocks. Try capping FPS to 60 or improving cooling.")
            ))
        }
        if thermal.lowPowerEverOn {
            out.append(Finding(
                id: "low-power-mode",
                severity: .warning,
                title: L("Low Power Mode was enabled"),
                detail: L("iOS Low Power Mode caps display refresh rate and throttles CPU/GPU frequency."),
                suggestion: L("Turn off Low Power Mode in Control Center for full performance.")
            ))
        }

        // 3. Memory & compression pressure
        let physRatio = deviceRAMMB.map { $0 > 0 ? Double(memory.peakPhysMB) / Double($0) : 0.0 } ?? 0.0
        if memory.peakPhysMB >= 5800 || physRatio >= 0.80 || memory.peakCompressedMB >= 2200 {
            out.append(Finding(
                id: "memory-critical",
                severity: .critical,
                title: L("Severe memory pressure (Jetsam risk)"),
                detail: LF("Peak physical footprint reached %@ MB with %@ MB compressed.",
                           "\(memory.peakPhysMB)", "\(memory.peakCompressedMB)"),
                suggestion: L("Lower in-game texture quality and close other apps to avoid iPadOS Jetsam termination.")
            ))
        } else if memory.peakCompressedMB >= 1200 || memory.peakPhysMB >= 4800 || memory.lookupCachePeakMB >= 300 {
            var parts: [String] = []
            if memory.peakPhysMB > 0 { parts.append("phys \(memory.peakPhysMB) MB") }
            if memory.peakCompressedMB > 0 { parts.append("compressed \(memory.peakCompressedMB) MB") }
            if memory.lookupCachePeakMB >= 300 {
                parts.append("lookup-cache \(memory.lookupCachePeakMB) MB (\(memory.lookupCachePeakThreads) threads)")
            }
            out.append(Finding(
                id: "memory-pressure",
                severity: .warning,
                title: L("High memory compression pressure"),
                detail: parts.joined(separator: " · "),
                suggestion: L("Heavy RAM compression steals CPU cycles and adds hitching. Lowering texture quality helps.")
            ))
        }
        if memory.jitPoolSmall, let got = memory.jitPoolMB {
            out.append(Finding(
                id: "small-jit-pool",
                severity: .warning,
                title: L("Smaller JIT pool than requested"),
                detail: LF("Allocated %@ MB because iPadOS had no larger contiguous gap.", "\(got)"),
                suggestion: L("Relaunch Madeira or enable pool-split = 1 if large games run out of code space.")
            ))
        }

        // 4. Performance bottleneck classification (GPU vs CPU/Emulation)
        if let perf = performance, perf.gameplayWindows >= 4 {
            if perf.avgGPUBusyPct >= 80.0 && perf.avgFPS < 58.0 {
                out.append(Finding(
                    id: "gpu-bound",
                    severity: .warning,
                    title: L("GPU-bound frame rate"),
                    detail: LF("Gameplay averaged %@ FPS with %@%% GPU busy (%@ ms/frame).",
                               String(format: "%.1f", perf.avgFPS),
                               String(format: "%.0f", perf.avgGPUBusyPct),
                               String(format: "%.1f", perf.avgGPUMsPerFrame)),
                    suggestion: L("Lower render resolution (e.g. 720p or 540p with MetalFX/FSR1) or turn down shadows and post-processing.")
                ))
            } else if perf.avgGPUBusyPct < 55.0 && perf.avgFPS < 55.0 {
                out.append(Finding(
                    id: "cpu-bound",
                    severity: .warning,
                    title: L("CPU / emulation-bound frame rate"),
                    detail: LF("Gameplay averaged %@ FPS while GPU busy was only %@%% (%@ ms/frame).",
                               String(format: "%.1f", perf.avgFPS),
                               String(format: "%.0f", perf.avgGPUBusyPct),
                               String(format: "%.1f", perf.avgGPUMsPerFrame)),
                    suggestion: L("Lowering resolution will not help much here. Reduce CPU-heavy game settings (crowd, physics, view distance).")
                ))
            } else if perf.avgFPS >= 58.0 && thermal.peakState <= .fair && anomalies.maxPromoteGapMs < 120.0 {
                out.append(Finding(
                    id: "perf-good",
                    severity: .good,
                    title: L("Strong native frame rate"),
                    detail: LF("Gameplay averaged %@ FPS (median %@ FPS, GPU busy %@%%).",
                               String(format: "%.1f", perf.avgFPS),
                               String(format: "%.1f", perf.medianFPS),
                               String(format: "%.0f", perf.avgGPUBusyPct)),
                    suggestion: nil
                ))
            }

            if perf.maxReadbackWaitMs >= 2.0 {
                out.append(Finding(
                    id: "readback-wait",
                    severity: .warning,
                    title: L("GPU readback stalls detected"),
                    detail: LF("Peak Map readback wait reached %@ ms/frame.", String(format: "%.1f", perf.maxReadbackWaitMs)),
                    suggestion: L("CPU-GPU synchronous readbacks are stalling rendering in this game.")
                ))
            }
        }

        // 5. FrameGen status
        if let fg = frameGen {
            let heavyClamp = fg.mode.isAdaptive && fg.totalReal >= 200 && fg.clamped * 4 > fg.totalReal
            if fg.maxWaitMs >= 5.0 || fg.dropped > 0 || heavyClamp {
                out.append(Finding(
                    id: "framegen-pressure",
                    severity: .warning,
                    title: L("Frame generation pacing contention"),
                    detail: LF("Max drawable wait %@ ms, dropped %@, clamped %@.",
                               String(format: "%.1f", fg.maxWaitMs), "\(fg.dropped)", "\(fg.clamped)"),
                    suggestion: L("Try lowering render resolution slightly so FrameGen has enough GPU headroom.")
                ))
            } else if let mult = fg.effectiveMultiplier {
                let estText = fg.estimatedDisplayFPS.map { String(format: "%.0f", $0) } ?? "--"
                let lagText = fg.avgLagMs.map { String(format: "%.1f", $0) } ?? "--"
                out.append(Finding(
                    id: "framegen-healthy",
                    severity: .good,
                    title: L("Frame generation working smoothly"),
                    detail: LF("%@ achieved %@x effective output (~%@ FPS, avg lag %@ ms).",
                               fg.mode.title, String(format: "%.2f", mult), estText, lagText),
                    suggestion: nil
                ))
            }
        }

        // 5b. Hardware VRR telemetry
        if let vrr, vrr.totalPasses > 0 {
            let resolveText = vrr.avgResolveMs.map { String(format: "%.2f", $0) } ?? "--"
            out.append(Finding(
                id: "vrr-active",
                severity: .info,
                title: L("Hardware VRR active"),
                detail: LF("%@ scaled %@ 3D passes (active rate %@%%, min %@%%, avg resolve %@ ms).",
                           vrr.mode.title,
                           LogAnalyzer.formatCompactCount(vrr.totalPasses),
                           "\(vrr.lastRatePct)",
                           "\(vrr.minRatePct)",
                           resolveText),
                suggestion: nil
            ))
        }

        // 6. Main-thread / present stalls & emulation storms
        if anomalies.maxPromoteGapMs >= 150.0 {
            out.append(Finding(
                id: "promote-hitch",
                severity: .warning,
                title: L("Main-thread DisplayLink hitches"),
                detail: LF("Longest main-thread gap reached %@ ms (%@ gaps >= 100 ms).",
                           String(format: "%.1f", anomalies.maxPromoteGapMs), "\(anomalies.promoteGapsOver100ms)"),
                suggestion: L("Long main-thread stalls freeze frame pacing briefly (often from UI/log work or memory pressure).")
            ))
        }
        if anomalies.gameStallCount > 0 {
            out.append(Finding(
                id: "game-stall",
                severity: .warning,
                title: L("Game presentation stalls detected"),
                detail: LF("Presenting paused %@ time(s), longest %@ s.",
                           "\(anomalies.gameStallCount)", String(format: "%.1f", anomalies.maxGameStallSec)),
                suggestion: L("Usually caused by shader compilation, asset loading or CPU spikes.")
            ))
        }
        if anomalies.vu2TotalSum >= 100_000 || anomalies.emulatedStoresMax >= 200_000
            || anomalies.smcWritesMax >= 5_000 || anomalies.rtcsSeenMax >= 2_000 {
            var parts: [String] = []
            if anomalies.vu2TotalSum > 0 { parts.append("VU2 unwinds \(LogAnalyzer.formatCompactCount(anomalies.vu2TotalSum))") }
            if anomalies.emulatedStoresMax > 0 { parts.append("emulated stores \(LogAnalyzer.formatCompactCount(anomalies.emulatedStoresMax))") }
            if anomalies.smcWritesMax > 0 { parts.append("SMC writes \(LogAnalyzer.formatCompactCount(anomalies.smcWritesMax))") }
            if anomalies.rtcsSeenMax > 0 { parts.append("RTCS \(LogAnalyzer.formatCompactCount(anomalies.rtcsSeenMax))") }
            out.append(Finding(
                id: "emu-storm",
                severity: .info,
                title: L("Heavy CPU exception / emulation traffic"),
                detail: parts.joined(separator: " · "),
                suggestion: L("This game triggers frequent FEX/Wine emulation traps, which can cap CPU-side frame rate.")
            ))
        }

        // 7. Positive thermal note only when runtime thermal telemetry was actually recorded
        if thermal.sawRuntimeThermal && (thermal.peakState == .nominal || thermal.peakState == .fair) {
            if !out.contains(where: { $0.id == "thermal-inferred" }) {
                out.append(Finding(
                    id: "thermal-ok",
                    severity: .good,
                    title: L("Thermal state stayed healthy"),
                    detail: LF("Peak logged thermal state was %@.", thermal.peakState.localizedName),
                    suggestion: nil
                ))
            }
        }

        out.sort { $0.severity < $1.severity }
        return out
    }

    // MARK: - Parsing & Formatting Helpers

    static func formatBytes(_ bytes: UInt64) -> String {
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        } else if bytes >= 1024 {
            return String(format: "%.0f KB", Double(bytes) / 1024.0)
        }
        return "\(bytes) B"
    }

    static func formatCompactCount(_ n: UInt64) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000.0) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000.0) }
        return "\(n)"
    }

    fileprivate static func tokenAfter(_ text: String, marker: String, delimiters: Set<Character>) -> String? {
        guard let r = text.range(of: marker, options: .literal) else { return nil }
        let value = text[r.upperBound...].prefix { !delimiters.contains($0) }
        return value.isEmpty ? nil : String(value)
    }

    fileprivate static func intAfter(_ text: String, marker: String) -> Int? {
        guard let r = text.range(of: marker, options: .literal) else { return nil }
        return leadingInt(text[r.upperBound...])
    }

    fileprivate static func uint64After(_ text: String, marker: String) -> UInt64? {
        guard let r = text.range(of: marker, options: .literal) else { return nil }
        return leadingUInt64(text[r.upperBound...])
    }

    fileprivate static func doubleAfter(_ text: String, marker: String) -> Double? {
        guard let r = text.range(of: marker, options: .literal) else { return nil }
        return leadingDouble(text[r.upperBound...])
    }

    fileprivate static func leadingInt(_ slice: Substring) -> Int? {
        var s = slice.drop { $0 == " " }
        var neg = false
        if s.first == "-" { neg = true; s = s.dropFirst() }
        let digits = s.prefix { $0.isNumber }
        guard let v = Int(digits) else { return nil }
        return neg ? -v : v
    }

    fileprivate static func leadingUInt64(_ slice: Substring) -> UInt64? {
        let digits = slice.drop { $0 == " " }.prefix { $0.isNumber }
        return digits.isEmpty ? nil : UInt64(digits)
    }

    fileprivate static func leadingDouble(_ slice: Substring) -> Double? {
        let s = slice.drop { $0 == " " }
        var seenDot = false
        var seenDigit = false
        var end = s.startIndex
        for idx in s.indices {
            let c = s[idx]
            if idx == s.startIndex && (c == "-" || c == "+") {
                end = s.index(after: idx)
            } else if c.isNumber {
                seenDigit = true
                end = s.index(after: idx)
            } else if c == "." && !seenDot {
                seenDot = true
                end = s.index(after: idx)
            } else {
                break
            }
        }
        guard seenDigit else { return nil }
        return Double(s[..<end])
    }

    fileprivate static func stripOuterQuotes(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("\"") { s.removeFirst() }
        if s.hasSuffix("\"") { s.removeLast() }
        return s
    }
}

#if canImport(UIKit)

// MARK: - Log Discovery & Diagnostics Sheet

private struct LogSourceFile: Identifiable, Hashable, Sendable {
    let url: URL
    let label: String
    let sizeBytes: UInt64
    let modifiedAt: Date?
    let isImported: Bool

    var id: String { url.path }

    var subtitle: String {
        var parts = [LogAnalyzer.formatBytes(sizeBytes)]
        if let modifiedAt {
            parts.append(modifiedAt.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }

    static func discover() -> [LogSourceFile] {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return [] }
        var result: [LogSourceFile] = []
        var seenPaths = Set<String>()

        func appendIfExists(_ url: URL, label: String, skipEmpty: Bool) {
            guard seenPaths.insert(url.path).inserted, fm.fileExists(atPath: url.path) else { return }
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            if skipEmpty && size == 0 { return }
            let mod = attrs?[.modificationDate] as? Date
            result.append(LogSourceFile(url: url, label: label, sizeBytes: size, modifiedAt: mod, isImported: false))
        }

        appendIfExists(docs.appendingPathComponent("madeira-log.txt"), label: L("Current log"), skipEmpty: false)
        appendIfExists(docs.appendingPathComponent(LogSummary.gameLogName), label: L("Last game log"), skipEmpty: true)
        appendIfExists(docs.appendingPathComponent("madeira-log.prev.txt"), label: L("Previous run"), skipEmpty: true)

        let logsDir = docs.appendingPathComponent("logs", isDirectory: true)
        let saved = ((try? fm.contentsOfDirectory(
            at: logsDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? [])
            .filter { $0.pathExtension.lowercased() == "txt" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
        for file in saved.prefix(25) {
            appendIfExists(file, label: file.lastPathComponent, skipEmpty: true)
        }
        return result
    }
}

struct LogAnalyzerLink: View {
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label("Analyze log", systemImage: "waveform.path.ecg")
        }
        .sheet(isPresented: $presented) {
            NavigationStack {
                LogAnalyzerView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { presented = false }
                        }
                    }
            }
        }
    }
}

private struct LogAnalyzerView: View {
    @State private var sources: [LogSourceFile] = []
    @State private var selectedURL: URL?
    @State private var importedFile: LogSourceFile?
    @State private var analyzing = false
    @State private var report: LogAnalyzer.Report?
    @State private var errorMessage: String?
    @State private var showImporter = false
    @State private var copied = false

    private var allSources: [LogSourceFile] {
        if let importedFile, !sources.contains(where: { $0.url == importedFile.url }) {
            return [importedFile] + sources
        }
        return sources
    }

    var body: some View {
        Form {
            sourceSection
            if analyzing {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Analyzing log…")
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(.red)
                }
            } else if let report {
                overviewSection(report)
                findingsSection(report)
                if let perf = report.performance { performanceSection(perf) }
                if let fg = report.frameGen { frameGenSection(fg) }
                if let vrr = report.vrr { vrrSection(vrr) }
                thermalSection(report.thermal)
                memorySection(report.memory, deviceRAMMB: report.deviceRAMMB)
                if hasAnomaliesToShow(report.anomalies) { anomaliesSection(report.anomalies) }
                if hasStabilityToShow(report.stability) { stabilitySection(report.stability) }
                actionsSection(report)
            }
        }
        .navigationTitle("Log checkup")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.plainText, .text, .log, .data],
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
        .task {
            reloadSourcesAndAnalyze(pickBestDefault: true)
        }
    }

    // MARK: - Sections

    private var sourceSection: some View {
        Section {
            if !allSources.isEmpty {
                Picker("Log source", selection: Binding<URL?>(
                    get: { selectedURL },
                    set: { newValue in
                        selectedURL = newValue
                        if let url = newValue { runAnalysis(on: url) }
                    }
                )) {
                    ForEach(allSources) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.label)
                            Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(Optional(item.url))
                    }
                }
            }
            HStack {
                Button {
                    reloadSourcesAndAnalyze(pickBestDefault: false)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(analyzing)
                Spacer()
                Button {
                    showImporter = true
                } label: {
                    Label("Import log", systemImage: "folder.badge.plus")
                }
                .disabled(analyzing)
            }
            .buttonStyle(.borderless)
        } footer: {
            Text("Streams the selected log file locally without uploading anything. Pick a recent run or import any .txt log.")
        }
    }

    private func overviewSection(_ report: LogAnalyzer.Report) -> some View {
        Section("Summary") {
            HStack(spacing: 12) {
                Image(systemName: gradeSymbol(report.grade))
                    .font(.title2)
                    .foregroundStyle(gradeColor(report.grade))
                VStack(alignment: .leading, spacing: 3) {
                    Text(report.grade.title)
                        .font(.headline)
                    if let game = report.gameName {
                        Text(game).font(.subheadline)
                    }
                    Text(overviewSubtitle(report))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)

            if let build = report.buildVersion {
                LabeledContent("Build", value: build)
            }
            if let model = report.deviceModel {
                let ram = report.deviceRAMMB.map { " · \($0) MB" } ?? ""
                let hz = report.panelMaxHz.map { " · \($0) Hz" } ?? ""
                LabeledContent("Device", value: model + ram + hz)
            }
            if let res = report.renderResolution {
                LabeledContent("Render", value: res + (report.upscalerSummary.map { " → \($0)" } ?? ""))
            } else if let up = report.upscalerSummary {
                LabeledContent("Upscaling", value: up)
            }
        }
    }

    private func findingsSection(_ report: LogAnalyzer.Report) -> some View {
        Section("Findings & Recommendations") {
            if report.findings.isEmpty {
                Text("No notable issues detected in this log.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(report.findings) { finding in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: severitySymbol(finding.severity))
                                .foregroundStyle(severityColor(finding.severity))
                            Text(finding.title)
                                .font(.subheadline.weight(.semibold))
                        }
                        Text(finding.detail)
                            .font(.caption)
                            .foregroundStyle(.primary)
                        if let suggestion = finding.suggestion {
                            Text(suggestion)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func performanceSection(_ perf: LogAnalyzer.PerformanceSummary) -> some View {
        Section("Performance") {
            LabeledContent("Gameplay FPS", value: String(format: "%.1f avg · %.1f med", perf.avgFPS, perf.medianFPS))
            LabeledContent("FPS range", value: String(format: "P10 %.1f · %.1f–%.1f", perf.p10FPS, perf.minFPS, perf.maxFPS))
            LabeledContent("GPU load", value: String(format: "%.0f%% · %.1f ms (peak %.1f ms)", perf.avgGPUBusyPct, perf.avgGPUMsPerFrame, perf.peakGPUMsPerFrame))
            if let eFps = perf.earlyAvgFPS, let lFps = perf.lateAvgFPS,
               let eMs = perf.earlyAvgGPUMs, let lMs = perf.lateAvgGPUMs {
                LabeledContent("Early → Late", value: String(format: "%.1f→%.1f FPS · %.1f→%.1f ms", eFps, lFps, eMs, lMs))
            }
            if perf.maxReadbackWaitMs >= 0.5 {
                LabeledContent("Readback Map wait", value: String(format: "max %.1f ms/frame", perf.maxReadbackWaitMs))
            }
            if !perf.buckets.isEmpty {
                ForEach(perf.buckets) { b in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(b.kind.title).font(.caption.weight(.medium))
                            Spacer()
                            Text("\(b.samples)").font(.caption2).foregroundStyle(.secondary)
                        }
                        Text(String(format: "%.1f FPS · GPU %.1f ms (%.0f%%)", b.avgFPS, b.avgGPUMs, b.avgBusyPct))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func frameGenSection(_ fg: LogAnalyzer.FrameGenSummary) -> some View {
        Section("Frame generation") {
            LabeledContent("Mode", value: fg.mode.title)
            if let inS = fg.inputSize, let outS = fg.outputSize {
                let def = fg.deferredUpscale.map { $0 ? " (deferred)" : "" } ?? ""
                LabeledContent("Pipeline", value: "\(inS) → \(outS)\(def)")
            }
            if let mult = fg.effectiveMultiplier {
                let est = fg.estimatedDisplayFPS.map { String(format: " (~%.0f FPS)", $0) } ?? ""
                LabeledContent("Effective output", value: String(format: "%.2fx%@", mult, est))
            }
            if let lag = fg.avgLagMs {
                let maxL = fg.maxLagMs.map { String(format: " (max %.1f ms)", $0) } ?? ""
                LabeledContent("Latency", value: String(format: "%.1f ms%@", lag, maxL))
            }
            LabeledContent("Drawable wait", value: String(format: "max %.1f ms", fg.maxWaitMs))
            if let vt = fg.avgVTMs {
                LabeledContent("ANE AI synth", value: String(format: "%.1f ms", vt))
            }
            if let dgpu = fg.avgDisplayGPUMs {
                LabeledContent("Display synth GPU", value: String(format: "%.1f ms", dgpu))
            }
            if fg.mode.isAdaptive {
                LabeledContent("Counters", value: "real \(fg.totalReal) · shown \(fg.totalShown) · bypass \(fg.hiBypass)")
                LabeledContent("Pacing", value: "clamp \(fg.clamped) · drop \(fg.dropped) · dskip \(fg.dispSkipped) · pskip \(fg.paceSkipped)")
                if let pace = fg.lastPaceEnabled {
                    LabeledContent("Adaptive pace", value: pace ? L("Active") : L("Off"))
                }
            } else {
                LabeledContent("Counters", value: "gen \(fg.totalGenerated) / \(fg.totalFrames) · drop \(fg.dropped) · cut \(fg.sceneCuts)")
            }
        }
    }

    private func vrrSection(_ vrr: LogAnalyzer.VRRSummary) -> some View {
        Section("Dynamic rendering rate (VRR)") {
            LabeledContent("Mode", value: vrr.mode.title)
            LabeledContent("Active rate", value: "\(vrr.lastRatePct)% (min \(vrr.minRatePct)%)")
            let skipSuffix = vrr.topSkipReason.map { " (\($0))" } ?? ""
            LabeledContent("VRR passes", value: "\(LogAnalyzer.formatCompactCount(vrr.totalPasses)) · skip \(LogAnalyzer.formatCompactCount(vrr.totalSkipped))\(skipSuffix)")
            if let rMs = vrr.avgResolveMs {
                LabeledContent("Resolve time", value: String(format: "%.2f ms", rMs))
            }
            if vrr.switches > 0 {
                LabeledContent("Auto switches", value: "\(vrr.switches)")
            }
        }
    }

    private func thermalSection(_ thermal: LogAnalyzer.ThermalSummary) -> some View {
        Section("Thermal") {
            LabeledContent("Peak thermal") {
                Text(thermal.peakState.localizedName)
                    .fontWeight(.semibold)
                    .foregroundStyle(thermalColor(thermal.peakState))
            }
            if thermal.initialState != .unknown {
                LabeledContent("Start thermal", value: thermal.initialState.localizedName)
            }
            if thermal.lowPowerEverOn {
                LabeledContent("Low Power Mode", value: L("On"))
                    .foregroundStyle(.orange)
            }
            if thermal.thermalCapTriggered {
                LabeledContent("Thermal FPS cap", value: L("Triggered"))
                    .foregroundStyle(.orange)
            }
            ForEach(thermal.transitions.prefix(12)) { ev in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(ev.time ?? "--:--:--")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Text(ev.detail)
                        .font(.caption)
                }
            }
        }
    }

    private func memorySection(_ memory: LogAnalyzer.MemorySummary, deviceRAMMB: Int?) -> some View {
        Section("Memory & JIT pool") {
            if memory.footprintSamples > 0 {
                let pct = deviceRAMMB.flatMap { $0 > 0 ? String(format: " (%.0f%%)", Double(memory.peakPhysMB) * 100.0 / Double($0)) : nil } ?? ""
                LabeledContent("Peak footprint", value: "\(memory.peakPhysMB) MB\(pct)")
                LabeledContent("Compressed RAM", value: "peak \(memory.peakCompressedMB) MB · avg \(memory.avgCompressedMB) MB")
                LabeledContent("Internal / External", value: "\(memory.peakInternalMB) MB / \(memory.peakExternalMB) MB")
            }
            if memory.lookupCachePeakMB > 0 {
                LabeledContent("FEX lookup cache", value: "\(memory.lookupCachePeakMB) MB (\(memory.lookupCachePeakThreads) threads)")
            }
            if let pool = memory.jitPoolMB {
                let peak = memory.jitPoolPeakMB.map { " · peak \($0) MB" } ?? ""
                let exh = memory.jitPoolExhausted > 0 ? " · EXHAUSTED \(memory.jitPoolExhausted)x" : ""
                LabeledContent("JIT pool", value: "\(pool) MB\(peak)\(exh)")
            }
            if memory.footprintSamples == 0 && memory.lookupCachePeakMB == 0 && memory.jitPoolMB == nil {
                Text("No memory telemetry in this log.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func anomaliesSection(_ anomalies: LogAnalyzer.AnomalySummary) -> some View {
        Section("Stalls & Emulation") {
            if let hz = anomalies.avgPromoteHz {
                LabeledContent("DisplayLink", value: String(format: "%.1f Hz · max gap %.1f ms", hz, anomalies.maxPromoteGapMs))
                if anomalies.promoteGapsOver100ms > 0 {
                    LabeledContent("Hitches (>=100 ms)", value: "\(anomalies.promoteGapsOver100ms)")
                }
            }
            if anomalies.gameStallCount > 0 {
                LabeledContent("Present stalls", value: String(format: "%dx (max %.1f s)", anomalies.gameStallCount, anomalies.maxGameStallSec))
            }
            if anomalies.vu2TotalSum > 0 {
                LabeledContent("VU2 unwinds", value: "\(LogAnalyzer.formatCompactCount(anomalies.vu2TotalSum)) (\(anomalies.vu2Threads) threads)")
            }
            if anomalies.emulatedStoresMax > 0 {
                LabeledContent("Emulated stores", value: LogAnalyzer.formatCompactCount(anomalies.emulatedStoresMax))
            }
            if anomalies.smcWritesMax > 0 {
                LabeledContent("SMC writes", value: LogAnalyzer.formatCompactCount(anomalies.smcWritesMax))
            }
            if anomalies.rtcsSeenMax > 0 {
                LabeledContent("RTCS exceptions", value: LogAnalyzer.formatCompactCount(anomalies.rtcsSeenMax))
            }
            if anomalies.unalignedBackpatchMax > 0 {
                LabeledContent("Unaligned backpatch", value: LogAnalyzer.formatCompactCount(anomalies.unalignedBackpatchMax))
            }
            ForEach(anomalies.hardErrors) { he in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(he.status)" + (he.module.map { " · \($0)" } ?? ""))
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.red)
                    Text(he.message)
                        .font(.caption)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func stabilitySection(_ stability: LogAnalyzer.StabilitySummary) -> some View {
        Section("Stability & Errors") {
            ForEach(stability.crashes, id: \.self) { crash in
                Text(crash).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            ForEach(stability.helperCrashes, id: \.self) { crash in
                Text(crash).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            ForEach(stability.oomDLLs, id: \.self) { dll in
                Text("OOM: \(dll)").font(.caption).foregroundStyle(.red)
            }
            if !stability.missingDLLs.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Missing DLLs").font(.caption.weight(.semibold))
                    Text(stability.missingDLLs.prefix(12).joined(separator: ", "))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if !stability.processExits.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Process exits").font(.caption.weight(.semibold))
                    Text(stability.processExits.prefix(8).joined(separator: ", "))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func actionsSection(_ report: LogAnalyzer.Report) -> some View {
        Section("Export checkup") {
            Button {
                UIPasteboard.general.string = report.exportText
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { copied = false }
            } label: {
                Label(copied ? L("Copied checkup report") : L("Copy checkup report"),
                      systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            ShareLink(item: PrivacyScrub.text(report.exportText)) {
                Label("Share checkup report", systemImage: "square.and.arrow.up")
            }
        }
    }

    // MARK: - Helpers

    private func reloadSourcesAndAnalyze(pickBestDefault: Bool) {
        let discovered = LogSourceFile.discover()
        sources = discovered
        if pickBestDefault || selectedURL == nil {
            if let current = discovered.first, current.sizeBytes >= 16_384 {
                selectedURL = current.url
            } else if let lastGame = discovered.first(where: { $0.url.lastPathComponent == LogSummary.gameLogName }) {
                selectedURL = lastGame.url
            } else {
                selectedURL = discovered.first?.url
            }
        }
        if let url = selectedURL {
            runAnalysis(on: url)
        }
    }

    private func runAnalysis(on url: URL) {
        analyzing = true
        errorMessage = nil
        copied = false
        let isImported = importedFile?.url == url
        Task {
            let parsed: LogAnalyzer.Report? = await Task.detached(priority: .userInitiated) {
                let accessed = isImported ? url.startAccessingSecurityScopedResource() : false
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                return LogAnalyzer.analyze(fileAt: url)
            }.value
            analyzing = false
            if let parsed {
                report = parsed
            } else {
                report = nil
                errorMessage = L("Could not read the selected log file.")
            }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            let mod = attrs?[.modificationDate] as? Date
            if accessed { url.stopAccessingSecurityScopedResource() }
            let item = LogSourceFile(url: url, label: url.lastPathComponent, sizeBytes: size, modifiedAt: mod, isImported: true)
            importedFile = item
            selectedURL = url
            runAnalysis(on: url)
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    private func overviewSubtitle(_ report: LogAnalyzer.Report) -> String {
        var parts = [LogAnalyzer.formatBytes(report.fileSizeBytes), "\(report.lineCount) lines"]
        if let span = report.timeSpanText { parts.append(span) }
        return parts.joined(separator: " · ")
    }

    private func hasAnomaliesToShow(_ a: LogAnalyzer.AnomalySummary) -> Bool {
        a.promoteSamples > 0 || a.gameStallCount > 0 || a.vu2TotalSum > 0
            || a.emulatedStoresMax > 0 || a.smcWritesMax > 0 || a.rtcsSeenMax > 0
            || a.unalignedBackpatchMax > 0 || !a.hardErrors.isEmpty
    }

    private func hasStabilityToShow(_ s: LogAnalyzer.StabilitySummary) -> Bool {
        !s.crashes.isEmpty || !s.helperCrashes.isEmpty || !s.oomDLLs.isEmpty || !s.missingDLLs.isEmpty || !s.processExits.isEmpty
    }

    private func gradeSymbol(_ grade: LogAnalyzer.HealthGrade) -> String {
        switch grade {
        case .healthy: return "checkmark.seal.fill"
        case .caution: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        case .noSession: return "doc.text.magnifyingglass"
        }
    }

    private func gradeColor(_ grade: LogAnalyzer.HealthGrade) -> Color {
        switch grade {
        case .healthy: return .green
        case .caution: return .orange
        case .critical: return .red
        case .noSession: return .secondary
        }
    }

    private func severitySymbol(_ s: LogAnalyzer.Severity) -> String {
        switch s {
        case .critical: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        case .good: return "checkmark.circle.fill"
        }
    }

    private func severityColor(_ s: LogAnalyzer.Severity) -> Color {
        switch s {
        case .critical: return .red
        case .warning: return .orange
        case .info: return .blue
        case .good: return .green
        }
    }

    private func thermalColor(_ t: LogAnalyzer.ThermalLevel) -> Color {
        switch t {
        case .nominal: return .green
        case .fair: return .yellow
        case .serious: return .orange
        case .critical: return .red
        case .unknown: return .secondary
        }
    }
}

#endif
