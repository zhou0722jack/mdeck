// Build 128: mdeck performance benchmark.
//
// Two halves that are compared side by side on one page:
//  • MadeiraNativeBenchmark: the device's own Metal GPU and ANE, measured
//    directly (no FEX, Wine or DXMT): 4,000 same-state / 3,000 state-churn
//    draws (CPU encode + GPU time), FP32 vs FP16 ray-march ALU, texture
//    bandwidth, and VideoToolbox low-latency frame interpolation on the ANE
//    at 960x540 and 1280x720.
//  • MDeckBench.exe (tools/mdeck-bench): the same workloads as a Windows
//    x86-64 D3D11 program through FEX -> Wine -> DXMT -> Metal. It writes
//    C:\Tools\MDeckBench_report.json, which BenchmarkReportStore reads.
//
// BenchmarkDiagnosis turns both into the translation overhead (ms and ×),
// the CPU / GPU split, the 1% low / P95 frame times and the potential of
// winemetal's redundant-state dedup and of FP16 shaders.
//
// The engine, report model, store and diagnosis need only Foundation, Metal
// and VideoToolbox, so tests/host/check-benchmark.py builds and runs them on
// the Mac; the SwiftUI page is iOS-only.
import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox
#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

// MARK: - Native benchmark report

struct NativeANEResult: Codable, Equatable, Identifiable {
    var width: Int
    var height: Int
    var supported: Bool
    var loadMs: Double
    var avgMs: Double
    var p95Ms: Double
    var runs: Int
    var error: String?
    var id: String { "\(width)x\(height)" }
    var label: String { "\(width)×\(height)" }
}

struct NativeBenchmarkReport: Codable, Equatable {
    var date: Date
    var device: String
    var width: Int
    var height: Int
    var sameStateDraws: Int
    var churnDraws: Int
    var sameStateCPUms: Double
    var sameStateGPUms: Double
    var churnCPUms: Double
    var churnGPUms: Double
    var aluFP32ms: Double
    var aluFP16ms: Double
    var bandwidthMs: Double
    var bandwidthGBs: Double
    var ane: [NativeANEResult]
    var errors: [String]

    var fp16Speedup: Double { aluFP16ms > 0 ? aluFP32ms / aluFP16ms : 0 }
    var sameStateUsPerDraw: Double { sameStateDraws > 0 ? sameStateCPUms * 1000 / Double(sameStateDraws) : 0 }
    var churnUsPerDraw: Double { churnDraws > 0 ? churnCPUms * 1000 / Double(churnDraws) : 0 }
}

/// One step of the native run, for the page's progress line.
struct NativeBenchmarkProgress: Equatable {
    var step: String
    var fraction: Double
}

enum NativeBenchmarkError: Error, Equatable {
    case noMetalDevice
    case shader(String)
    case resource(String)
}

// MARK: - Native Metal + ANE engine

/// Runs on a background task; every loop checks Task.isCancelled. Holds no
/// state between runs except the Metal device and queue.
final class MadeiraNativeBenchmark: @unchecked Sendable {
    static let width = 1280
    static let height = 720
    static let sameStateDraws = 4000
    static let churnDraws = 3000
    static let bandwidthLayers = 8
    static let textureSize = 512
    static let aneSizes: [(Int, Int)] = [(960, 540), (1280, 720)]
    static let aneRuns = 15

    let device: MTLDevice
    private let queue: MTLCommandQueue
    /// Measured repetitions (after 2 warm-ups) for each GPU test.
    var repetitions = 8

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        queue.label = "Madeira native benchmark"
    }

    // MARK: shaders

    static let gridSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 pos [[position]]; float2 uv; float4 col; };
    vertex VOut grid_vs(uint vid [[vertex_id]], const device float4 *verts [[buffer(0)]], constant float4 *cb [[buffer(1)]]) {
        float4 v = verts[vid];
        VOut o;
        o.pos = float4(v.xy * cb[0].z + cb[0].xy, 0.0, 1.0);
        o.uv = v.zw + cb[0].ww;
        o.col = cb[1];
        return o;
    }
    fragment float4 grid_ps_a(VOut i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        float4 c = t.sample(s, i.uv);
        return float4(c.rgb * i.col.rgb, 1.0);
    }
    fragment float4 grid_ps_b(VOut i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        float4 c = t.sample(s, i.uv * 2.0);
        return float4(c.bgr * i.col.rgb * 0.8 + 0.1, 0.85);
    }
    struct FSOut { float4 pos [[position]]; float2 uv; };
    vertex FSOut fs_vs(uint vid [[vertex_id]]) {
        float2 p = float2(vid == 2 ? 3.0 : -1.0, vid == 1 ? 3.0 : -1.0);
        FSOut o;
        o.pos = float4(p, 0.0, 1.0);
        o.uv = p * float2(0.5, -0.5) + 0.5;
        return o;
    }
    fragment float4 bw_ps(FSOut i [[stage_in]], constant float4 *u [[buffer(0)]],
                          texture2d<float> t0 [[texture(0)]], texture2d<float> t1 [[texture(1)]],
                          texture2d<float> t2 [[texture(2)]], texture2d<float> t3 [[texture(3)]], sampler s [[sampler(0)]]) {
        float2 uv = i.uv * u[0].z;
        float4 a = t0.sample(s, uv + u[1].xy);
        float4 b = t1.sample(s, uv * 1.37 + u[1].zw);
        float4 c = t2.sample(s, uv * 0.73 - u[1].yx);
        float4 d = t3.sample(s, uv * 1.11 + u[1].wz);
        float4 m = (a + b + c + d) * 0.25;
        return float4(m.rgb * (0.75 + 0.25 * u[0].y), u[0].w);
    }
    """

    /// The same ray-marched FBM terrain + fog + 4 GGX lights as MDeckBench's
    /// Stage 4, compiled once with REAL=float and once with REAL=half. Every
    /// literal goes through K() so the half build never promotes to float.
    static let aluSource = """
    #include <metal_stdlib>
    using namespace metal;
    #ifndef MDECK_HALF
    typedef float R; typedef float2 R2; typedef float3 R3;
    #define K(x) x##f
    #else
    typedef half R; typedef half2 R2; typedef half3 R3;
    #define K(x) x##h
    #endif
    struct FSOut { float4 pos [[position]]; float2 uv; };
    static R hash21(R2 p) {
        R3 p3 = fract(R3(p.x, p.y, p.x) * K(0.1031));
        p3 += dot(p3, p3.yzx + K(33.33));
        return fract((p3.x + p3.y) * p3.z);
    }
    static R noise2(R2 p) {
        R2 i = floor(p);
        i = i - floor(i / K(289.0)) * K(289.0);
        R2 f = fract(p);
        R2 w = f * f * (K(3.0) - K(2.0) * f);
        R a = hash21(i);
        R b = hash21(i + R2(K(1.0), K(0.0)));
        R c = hash21(i + R2(K(0.0), K(1.0)));
        R d = hash21(i + R2(K(1.0), K(1.0)));
        return mix(mix(a, b, w.x), mix(c, d, w.x), w.y);
    }
    static R fbm(R2 p) {
        R s = K(0.0); R a = K(0.5);
        for (int k = 0; k < 5; k++) { s += a * noise2(p); p = p * K(2.03) + R2(K(1.7), K(9.2)); a *= K(0.5); }
        return s;
    }
    static R ggx(R3 n, R3 v, R3 l, R rough) {
        R3 hv = v + l;
        R3 h = hv / max(sqrt(dot(hv, hv)), K(0.001));
        R nh = max(dot(n, h), K(0.0)); R nl = max(dot(n, l), K(0.0)); R nv = max(dot(n, v), K(0.001));
        R a = rough * rough; R a2 = a * a;
        R d = nh * nh * (a2 - K(1.0)) + K(1.0);
        R dd = a2 / (K(3.14159) * d * d + K(0.001));
        R k = (rough + K(1.0)) * (rough + K(1.0)) * K(0.125);
        R g = (nl / (nl * (K(1.0) - k) + k)) * (nv / (nv * (K(1.0) - k) + k));
        R om = saturate(K(1.0) - max(dot(h, v), K(0.0)));
        R om2 = om * om;
        R f = K(0.04) + K(0.96) * om2 * om2 * om;
        return dd * g * f / (K(4.0) * nl * nv + K(0.001));
    }
    vertex FSOut alu_vs(uint vid [[vertex_id]]) {
        float2 p = float2(vid == 2 ? 3.0 : -1.0, vid == 1 ? 3.0 : -1.0);
        FSOut o; o.pos = float4(p, 0.0, 1.0); o.uv = p * float2(0.5, -0.5) + 0.5; return o;
    }
    fragment float4 alu_ps(FSOut fi [[stage_in]], constant float4 &u [[buffer(0)]]) {
        R t = R(u.x);
        R2 sp = R2(fi.uv) * K(2.0) - K(1.0);
        sp.x *= R(u.y); sp.y = -sp.y;
        R3 ro = R3(sin(t * K(0.3)) * K(3.0), K(1.6) + sin(t * K(0.5)) * K(0.3), cos(t * K(0.3)) * K(3.0) - K(4.0) + t * K(0.4));
        R3 ta = R3(K(0.0), K(0.6), t * K(0.4));
        R3 fw = normalize(ta - ro);
        R3 rt = normalize(R3(fw.z, K(0.0), -fw.x));
        R3 up = cross(rt, fw);
        R3 rd = normalize(fw * K(1.6) + rt * sp.x + up * sp.y);
        R dist = K(0.2); R fog = K(0.0); R3 fogCol = R3(K(0.0));
        for (int s = 0; s < 16; s++) {
            R3 p = ro + rd * dist;
            R h = fbm(p.xz * K(0.7)) * K(1.2);
            R dh = p.y - h;
            R dens = exp(-max(p.y, K(0.0)) * K(1.5)) * K(0.08);
            fog += dens;
            fogCol += dens * R3(K(0.6), K(0.7), K(0.9)) * (K(0.6) + K(0.4) * sin(t + p.x * K(0.5)));
            dist += max(dh * K(0.6), K(0.12));
        }
        R3 pos = ro + rd * dist;
        R e = K(0.05);
        R hc = fbm(pos.xz * K(0.7)) * K(1.2);
        R hx = fbm((pos.xz + R2(e, K(0.0))) * K(0.7)) * K(1.2);
        R hz = fbm((pos.xz + R2(K(0.0), e)) * K(0.7)) * K(1.2);
        R3 n = normalize(R3(hc - hx, e, hc - hz));
        R3 v = -rd;
        R3 albedo = mix(R3(K(0.35), K(0.30), K(0.25)), R3(K(0.20), K(0.45), K(0.20)), saturate(fbm(pos.xz * K(3.0))));
        R rough = K(0.35) + K(0.4) * noise2(pos.xz * K(5.0));
        R3 col = albedo * K(0.08);
        for (int li = 0; li < 4; li++) {
            R fl = R(li);
            R3 lp = R3(sin(t * K(0.7) + fl * K(1.57)) * K(4.0), K(2.5) + fl * K(0.3), cos(t * K(0.7) + fl * K(1.57)) * K(4.0) + t * K(0.4));
            R3 ld = lp - pos;
            R dl = max(sqrt(dot(ld, ld)), K(0.001));
            R3 l = ld / dl;
            R att = K(1.0) / (K(1.0) + K(0.15) * dl * dl);
            R3 lc = R3(K(0.5) + K(0.5) * sin(fl * K(2.1)), K(0.5) + K(0.5) * sin(fl * K(2.1) + K(2.0)), K(0.5) + K(0.5) * sin(fl * K(2.1) + K(4.0))) * K(6.0);
            R nl = max(dot(n, l), K(0.0));
            col += (albedo * K(0.3183) + ggx(n, v, l, rough)) * lc * nl * att;
        }
        R fogAmt = saturate(K(1.0) - exp(-fog));
        col = mix(col, fogCol / max(fog, K(0.001)), fogAmt * K(0.6));
        col = col / (col + K(1.0));
        col = pow(max(saturate(col), R3(K(0.0005))), R3(K(0.4545)));
        return float4(float3(col), 1.0);
    }
    """

    private func library(_ source: String, half: Bool = false) throws -> MTLLibrary {
        let options = MTLCompileOptions()
        options.languageVersion = .version3_0
        if half { options.preprocessorMacros = ["MDECK_HALF": NSNumber(value: 1)] }
        do { return try device.makeLibrary(source: source, options: options) }
        catch { throw NativeBenchmarkError.shader(error.localizedDescription) }
    }

    private func pipeline(_ lib: MTLLibrary, vertex: String, fragment: String, blend: Bool) throws -> MTLRenderPipelineState {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: vertex)
        d.fragmentFunction = lib.makeFunction(name: fragment)
        guard d.vertexFunction != nil, d.fragmentFunction != nil else { throw NativeBenchmarkError.shader("\(vertex)/\(fragment) missing") }
        let a = d.colorAttachments[0]!
        a.pixelFormat = .bgra8Unorm
        if blend {
            a.isBlendingEnabled = true
            a.sourceRGBBlendFactor = .sourceAlpha
            a.destinationRGBBlendFactor = .oneMinusSourceAlpha
            a.sourceAlphaBlendFactor = .one
            a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        do { return try device.makeRenderPipelineState(descriptor: d) }
        catch { throw NativeBenchmarkError.shader(error.localizedDescription) }
    }

    // MARK: resources

    private func target(_ w: Int, _ h: Int) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { throw NativeBenchmarkError.resource("render target") }
        return t
    }

    /// Four 512x512 RGBA8 pattern textures, matching MDeckBench.exe's.
    private func patternTextures() throws -> [MTLTexture] {
        let n = Self.textureSize
        var out: [MTLTexture] = []
        for kind in 0..<4 {
            var px = [UInt32](repeating: 0, count: n * n)
            var seed: UInt64 = 0x1234 &+ UInt64(kind) &* 7919
            func rnd() -> Float {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                return Float(seed >> 40) / Float(1 << 24)
            }
            for y in 0..<n {
                for x in 0..<n {
                    let fx = Float(x) / Float(n), fy = Float(y) / Float(n)
                    var r: Float = 0, g: Float = 0, b: Float = 0
                    switch kind {
                    case 0:
                        let c = ((x / 32) + (y / 32)) & 1 == 1
                        r = c ? 0.9 : 0.2; g = 0.3 + 0.6 * fx; b = 0.3 + 0.6 * fy
                    case 1:
                        let d = ((fx - 0.5) * (fx - 0.5) + (fy - 0.5) * (fy - 0.5)).squareRoot()
                        let v = 0.5 + 0.5 * sin(d * 80)
                        r = v; g = 0.4 * v + 0.2; b = 1 - v
                    case 2:
                        let v = rnd()
                        r = v; g = rnd(); b = 0.5 * (v + rnd())
                    default:
                        let v = 0.5 + 0.5 * sin((fx + fy) * 120)
                        r = 0.2 + 0.7 * v; g = 0.8 * (1 - v); b = 0.5
                    }
                    func q(_ f: Float) -> UInt32 { UInt32(max(0, min(255, f * 255))) }
                    px[y * n + x] = q(b) | (q(g) << 8) | (q(r) << 16) | 0xFF00_0000
                }
            }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: n, height: n, mipmapped: false)
            d.usage = .shaderRead
            guard let t = device.makeTexture(descriptor: d) else { throw NativeBenchmarkError.resource("pattern texture") }
            px.withUnsafeBytes { raw in
                t.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: n * 4)
            }
            out.append(t)
        }
        return out
    }

    private func sampler() throws -> MTLSamplerState {
        let d = MTLSamplerDescriptor()
        d.minFilter = .linear; d.magFilter = .linear
        d.sAddressMode = .repeat; d.tAddressMode = .repeat
        guard let s = device.makeSamplerState(descriptor: d) else { throw NativeBenchmarkError.resource("sampler") }
        return s
    }

    private func pass(_ target: MTLTexture, clear: Bool) -> MTLRenderPassDescriptor {
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].texture = target
        p.colorAttachments[0].loadAction = clear ? .clear : .dontCare
        p.colorAttachments[0].storeAction = .store
        p.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1)
        return p
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : 0.5 * (s[s.count / 2 - 1] + s[s.count / 2])
    }

    static func percentile95(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        let i = max(0, min(s.count - 1, Int((0.95 * Double(s.count)).rounded(.up)) - 1))
        return s[i]
    }

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

    // MARK: 1. draw calls

    /// Median CPU encode ms and GPU ms for one frame of `draws` draws.
    func drawCallTest(churn: Bool, draws: Int) throws -> (cpu: Double, gpu: Double) {
        let lib = try library(Self.gridSource)
        let psos = [
            try pipeline(lib, vertex: "grid_vs", fragment: "grid_ps_a", blend: false),
            try pipeline(lib, vertex: "grid_vs", fragment: "grid_ps_b", blend: false),
            try pipeline(lib, vertex: "grid_vs", fragment: "grid_ps_a", blend: true),
            try pipeline(lib, vertex: "grid_vs", fragment: "grid_ps_b", blend: true),
        ]
        let textures = try patternTextures()
        let samp = try sampler()
        let rt = try target(Self.width, Self.height)
        // 80 x 50 grid of small quads, 4 vertices each (pos.xy, uv)
        let cols = 80, rows = 50
        var verts: [SIMD4<Float>] = []
        verts.reserveCapacity(cols * rows * 4)
        let cw: Float = 1.96 / Float(cols), ch: Float = 1.46 / Float(rows)
        for r in 0..<rows {
            for c in 0..<cols {
                let ax = -0.98 + cw * (Float(c) + 0.2), bx = ax + cw * 0.6
                let ay = -0.72 + ch * (Float(r) + 0.2), by = ay + ch * 0.6
                let u = Float(c) / Float(cols), v = Float(r) / Float(rows)
                verts += [SIMD4(ax, ay, u, v + 0.02), SIMD4(bx, ay, u + 0.02, v + 0.02), SIMD4(ax, by, u, v), SIMD4(bx, by, u + 0.02, v)]
            }
        }
        let indices: [UInt16] = [0, 1, 2, 2, 1, 3]
        guard let vb = device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<SIMD4<Float>>.stride),
              let ib = device.makeBuffer(bytes: indices, length: indices.count * 2),
              let cb = device.makeBuffer(length: 32) else { throw NativeBenchmarkError.resource("grid buffers") }
        let frame: [SIMD4<Float>] = [SIMD4(0.005, 0.005, 1, 0.1), SIMD4(0.9, 0.95, 1, 1)]
        memcpy(cb.contents(), frame, 32)
        let quads = cols * rows
        var cpu: [Double] = [], gpu: [Double] = []
        for rep in 0..<(repetitions + 2) {
            try Task.checkCancellation()
            let t0 = Self.now()
            guard let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: pass(rt, clear: true)) else { throw NativeBenchmarkError.resource("encoder") }
            enc.setVertexBuffer(vb, offset: 0, index: 0)
            enc.setFragmentSamplerState(samp, index: 0)
            if !churn {
                for i in 0..<draws {
                    // the same five re-binds MDeckBench's Stage 2 issues before every draw
                    enc.setRenderPipelineState(psos[0])
                    enc.setFragmentTexture(textures[0], index: 0)
                    enc.setVertexBuffer(cb, offset: 0, index: 1)
                    enc.setFragmentSamplerState(samp, index: 0)
                    enc.setCullMode(.none)
                    enc.drawIndexedPrimitives(type: .triangle, indexCount: 6, indexType: .uint16, indexBuffer: ib,
                                              indexBufferOffset: 0, instanceCount: 1, baseVertex: (i % quads) * 4, baseInstance: 0)
                }
            } else {
                var bytes = [SIMD4<Float>](repeating: .zero, count: 2)
                for i in 0..<draws {
                    let ph = Float(rep) * 0.1 + Float(i) * 0.37
                    bytes[0] = SIMD4(sin(ph) * 0.004, cos(ph) * 0.004, 1, Float(i & 7) * 0.1)
                    bytes[1] = SIMD4(0.5 + 0.5 * sin(ph), 0.6, 0.5 + 0.5 * cos(ph), 1)
                    enc.setVertexBytes(bytes, length: 32, index: 1)
                    enc.setRenderPipelineState(psos[(i & 1) | (((i >> 2) & 1) << 1)])
                    enc.setFragmentTexture(textures[(i >> 1) & 1 == 0 ? 1 : 3], index: 0)
                    enc.setFrontFacing((i >> 3) & 1 == 0 ? .clockwise : .counterClockwise)
                    enc.drawIndexedPrimitives(type: .triangle, indexCount: 6, indexType: .uint16, indexBuffer: ib,
                                              indexBufferOffset: 0, instanceCount: 1, baseVertex: (i % quads) * 4, baseInstance: 0)
                }
            }
            enc.endEncoding()
            cmd.commit()
            let encodeMs = Self.now() - t0
            cmd.waitUntilCompleted()
            if let error = cmd.error { throw NativeBenchmarkError.resource(error.localizedDescription) }
            if rep >= 2 {
                cpu.append(encodeMs)
                gpu.append(max(0, (cmd.gpuEndTime - cmd.gpuStartTime) * 1000))
            }
        }
        return (Self.median(cpu), Self.median(gpu))
    }

    // MARK: 2. ALU FP32 / FP16

    /// Median GPU ms of one 1280x720 full-screen ray-march frame.
    func aluTest(half: Bool) throws -> Double {
        let lib = try library(Self.aluSource, half: half)
        let pso = try pipeline(lib, vertex: "alu_vs", fragment: "alu_ps", blend: false)
        let rt = try target(Self.width, Self.height)
        let framesPerBuffer = 4
        var samples: [Double] = []
        for rep in 0..<(max(3, repetitions / 2) + 2) {
            try Task.checkCancellation()
            guard let cmd = queue.makeCommandBuffer() else { throw NativeBenchmarkError.resource("command buffer") }
            for f in 0..<framesPerBuffer {
                guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass(rt, clear: false)) else { throw NativeBenchmarkError.resource("encoder") }
                var u = SIMD4<Float>(Float(rep * framesPerBuffer + f) / 60, Float(Self.width) / Float(Self.height), Float(Self.width), Float(Self.height))
                enc.setRenderPipelineState(pso)
                enc.setFragmentBytes(&u, length: 16, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
            cmd.commit()
            cmd.waitUntilCompleted()
            if let error = cmd.error { throw NativeBenchmarkError.resource(error.localizedDescription) }
            if rep >= 2 { samples.append(max(0, (cmd.gpuEndTime - cmd.gpuStartTime) * 1000) / Double(framesPerBuffer)) }
        }
        return Self.median(samples)
    }

    // MARK: 3. bandwidth

    /// Median GPU ms of one frame of 8 blended layers x 4 samples, and its GB/s.
    func bandwidthTest() throws -> (ms: Double, gbs: Double) {
        let lib = try library(Self.gridSource)
        let opaque = try pipeline(lib, vertex: "fs_vs", fragment: "bw_ps", blend: false)
        let blended = try pipeline(lib, vertex: "fs_vs", fragment: "bw_ps", blend: true)
        let textures = try patternTextures()
        let samp = try sampler()
        let rt = try target(Self.width, Self.height)
        let framesPerBuffer = 4
        var samples: [Double] = []
        for rep in 0..<(max(3, repetitions / 2) + 2) {
            try Task.checkCancellation()
            guard let cmd = queue.makeCommandBuffer() else { throw NativeBenchmarkError.resource("command buffer") }
            for f in 0..<framesPerBuffer {
                guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass(rt, clear: true)) else { throw NativeBenchmarkError.resource("encoder") }
                enc.setFragmentTextures(textures, range: 0..<4)
                enc.setFragmentSamplerState(samp, index: 0)
                let t = Float(rep * framesPerBuffer + f) / 60
                for layer in 0..<Self.bandwidthLayers {
                    let ph = t * (0.05 + 0.01 * Float(layer))
                    var u: [SIMD4<Float>] = [
                        SIMD4(t, Float(layer) / Float(Self.bandwidthLayers - 1), Float(Self.width) / Float(Self.textureSize), layer == 0 ? 1 : 0.5),
                        SIMD4(ph, ph * 0.7 + Float(layer) * 0.13, -ph * 0.4, ph * 1.3 + Float(layer) * 0.29),
                    ]
                    enc.setRenderPipelineState(layer == 0 ? opaque : blended)
                    enc.setFragmentBytes(&u, length: 32, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
                enc.endEncoding()
            }
            cmd.commit()
            cmd.waitUntilCompleted()
            if let error = cmd.error { throw NativeBenchmarkError.resource(error.localizedDescription) }
            if rep >= 2 { samples.append(max(0, (cmd.gpuEndTime - cmd.gpuStartTime) * 1000) / Double(framesPerBuffer)) }
        }
        let ms = Self.median(samples)
        let bytes = Double(Self.width * Self.height * Self.bandwidthLayers) * (4 * 4 + 8)
        return (ms, ms > 0 ? bytes / (ms / 1000) / 1e9 : 0)
    }

    // MARK: 4. ANE frame interpolation

    /// Model load time and per-frame latency of VideoToolbox's low-latency
    /// frame interpolation (the engine of frame generation modes 3 and 4).
    /// The session always ends, also on error and cancellation.
    func aneTest(width: Int, height: Int, runs: Int = MadeiraNativeBenchmark.aneRuns) async -> NativeANEResult {
        var result = NativeANEResult(width: width, height: height, supported: false, loadMs: 0, avgMs: 0, p95Ms: 0, runs: 0, error: nil)
#if targetEnvironment(simulator)
        result.error = "simulator"
        return result
#else
        guard #available(iOS 26.0, macOS 26.0, *) else {
            result.error = "requires iOS 26"
            return result
        }
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported else {
            result.error = "not supported on this device"
            return result
        }
        guard let config = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 1) else {
            result.error = "configuration rejected"
            return result
        }
        result.supported = true
        guard let prev = Self.pixelBuffer(config.sourcePixelBufferAttributes, width, height, shift: 0),
              let cur = Self.pixelBuffer(config.sourcePixelBufferAttributes, width, height, shift: 6),
              let dst = Self.pixelBuffer(config.destinationPixelBufferAttributes, width, height, shift: nil) else {
            result.error = "pixel buffer allocation failed"
            return result
        }
        let processor = VTFrameProcessor()
        let t0 = Self.now()
        do {
            try processor.startSession(configuration: config)
        } catch {
            result.error = error.localizedDescription
            return result
        }
        defer { processor.endSession() }
        result.loadMs = Self.now() - t0
        var times: [Double] = []
        for i in 0..<(runs + 2) {
            if Task.isCancelled { result.error = "cancelled"; break }
            guard let fPrev = VTFrameProcessorFrame(buffer: prev, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2), timescale: 600)),
                  let fCur = VTFrameProcessorFrame(buffer: cur, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2 + 2), timescale: 600)),
                  let fDst = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: CMTime(value: CMTimeValue(i * 2 + 1), timescale: 600)),
                  let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: fCur, previousFrame: fPrev,
                                                                       interpolationPhase: [0.5], destinationFrames: [fDst]) else {
                result.error = "parameters rejected"
                break
            }
            let start = Self.now()
            do {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    processor.process(parameters: params) { _, error in
                        if let error { cont.resume(throwing: error) } else { cont.resume() }
                    }
                }
            } catch {
                result.error = error.localizedDescription
                break
            }
            if i >= 2 { times.append(Self.now() - start) }
        }
        result.runs = times.count
        if !times.isEmpty {
            result.avgMs = times.reduce(0, +) / Double(times.count)
            result.p95Ms = Self.percentile95(times)
        }
        return result
#endif
    }

    /// A 4:2:0 video-range buffer with VideoToolbox's attributes; `shift`
    /// draws a moving gradient so the interpolator sees real motion.
    static func pixelBuffer(_ vtAttributes: [String: Any], _ w: Int, _ h: Int, shift: Int?) -> CVPixelBuffer? {
        let extra: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var resolved: CFDictionary?
        guard CVPixelBufferCreateResolvedAttributesDictionary(kCFAllocatorDefault, [vtAttributes, extra] as CFArray, &resolved) == kCVReturnSuccess else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, resolved, &pb) == kCVReturnSuccess,
              let pb else { return nil }
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        if let shift, CVPixelBufferGetPlaneCount(pb) >= 2 {
            CVPixelBufferLockBaseAddress(pb, [])
            if let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                let p = y.assumingMemoryBound(to: UInt8.self)
                for row in 0..<h {
                    for col in 0..<w {
                        let v = ((col + shift) / 8 + row / 8) & 1 == 1 ? 200 : 40
                        p[row * stride + col] = UInt8(v + ((col + shift) & 31))
                    }
                }
            }
            if let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                memset(uv, 128, stride * CVPixelBufferGetHeightOfPlane(pb, 1))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
        }
        return pb
    }

    // MARK: full run

    /// About 5-8 s on an M-series iPad. Throws CancellationError when cancelled.
    func run(progress: @escaping @Sendable (NativeBenchmarkProgress) -> Void) async throws -> NativeBenchmarkReport {
        var report = NativeBenchmarkReport(date: Date(), device: device.name, width: Self.width, height: Self.height,
                                           sameStateDraws: Self.sameStateDraws, churnDraws: Self.churnDraws,
                                           sameStateCPUms: 0, sameStateGPUms: 0, churnCPUms: 0, churnGPUms: 0,
                                           aluFP32ms: 0, aluFP16ms: 0, bandwidthMs: 0, bandwidthGBs: 0, ane: [], errors: [])
        let steps = 5.0 + Double(Self.aneSizes.count)
        var done = 0.0
        func step(_ title: String) {
            progress(NativeBenchmarkProgress(step: title, fraction: done / steps))
            done += 1
        }
        func attempt(_ what: String, _ body: () throws -> Void) throws {
            do { try body() }
            catch is CancellationError { throw CancellationError() }
            catch { report.errors.append("\(what): \(error)") }
        }
        step(L("Metal: 4,000 same-state draws"))
        try attempt("draw_same_state") {
            let r = try drawCallTest(churn: false, draws: Self.sameStateDraws)
            report.sameStateCPUms = r.cpu; report.sameStateGPUms = r.gpu
        }
        step(L("Metal: 3,000 state-churn draws"))
        try attempt("draw_state_churn") {
            let r = try drawCallTest(churn: true, draws: Self.churnDraws)
            report.churnCPUms = r.cpu; report.churnGPUms = r.gpu
        }
        step(L("Metal: FP32 ray-march ALU"))
        try attempt("alu_fp32") { report.aluFP32ms = try aluTest(half: false) }
        step(L("Metal: FP16 ray-march ALU"))
        try attempt("alu_fp16") { report.aluFP16ms = try aluTest(half: true) }
        step(L("Metal: texture bandwidth"))
        try attempt("bandwidth") {
            let r = try bandwidthTest()
            report.bandwidthMs = r.ms; report.bandwidthGBs = r.gbs
        }
        for (w, h) in Self.aneSizes {
            try Task.checkCancellation()
            step(LF("ANE frame interpolation %@", "\(w)×\(h)"))
            let r = await aneTest(width: w, height: h)
            report.ane.append(r)
            if r.error == "cancelled" { throw CancellationError() }
        }
        progress(NativeBenchmarkProgress(step: L("Finished"), fraction: 1))
        return report
    }
}

// MARK: - Full-stack report (MDeckBench_report.json)

private extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }
    func number(_ key: Key) -> Double? {
        if let d = lenient(Double.self, key), d.isFinite { return d }
        if let s = lenient(String.self, key) { return Double(s) }
        return nil
    }
}

/// MDeckBench.exe's report. Every field is optional and decoded leniently, so
/// a report from another version, a truncated write or a hand edit never
/// crashes the page: unreadable fields are simply missing.
struct FullStackReport: Codable, Equatable {
    struct Resolution: Codable, Equatable {
        var width: Int?
        var height: Int?
    }

    struct Env: Codable, Equatable {
        var fastmath: Bool?
        var tso: String?
        var maxLatency: Int?
        var framegen: String?
        var probes: String?
        enum CodingKeys: String, CodingKey { case fastmath, tso, maxLatency = "max_latency", framegen, probes }
        init(fastmath: Bool? = nil, tso: String? = nil, maxLatency: Int? = nil, framegen: String? = nil, probes: String? = nil) {
            self.fastmath = fastmath; self.tso = tso; self.maxLatency = maxLatency; self.framegen = framegen; self.probes = probes
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            fastmath = c.lenient(Bool.self, .fastmath)
            tso = c.lenient(String.self, .tso)
            maxLatency = c.number(.maxLatency).map { Int($0) }
            framegen = c.lenient(String.self, .framegen)
            probes = c.lenient(String.self, .probes)
        }
    }

    struct Stage: Codable, Equatable, Identifiable {
        var index: Int?
        var id: String
        var title: String?
        var ran: Bool?
        var ok: Bool?
        var error: String?
        var frames: Int?
        var seconds: Double?
        var avgFps: Double?
        var avgMs: Double?
        var medianMs: Double?
        var p95Ms: Double?
        var low1Fps: Double?
        var submitMs: Double?
        var drawsPerFrame: Int?
        var kdrawsPerSec: Double?
        var usPerDraw: Double?
        var bottleneck: String?
        var metrics: [String: Double]

        enum CodingKeys: String, CodingKey {
            case index, id, title, ran, ok, error, frames, seconds
            case avgFps = "avg_fps", avgMs = "avg_ms", medianMs = "median_ms", p95Ms = "p95_ms", low1Fps = "low1_fps"
            case submitMs = "submit_ms", drawsPerFrame = "draws_per_frame", kdrawsPerSec = "kdraws_per_sec"
            case usPerDraw = "us_per_draw", bottleneck, metrics
        }

        init(id: String, ok: Bool = true, avgFps: Double? = nil, avgMs: Double? = nil, p95Ms: Double? = nil, low1Fps: Double? = nil,
             submitMs: Double? = nil, drawsPerFrame: Int? = nil, usPerDraw: Double? = nil, bottleneck: String? = nil,
             metrics: [String: Double] = [:]) {
            self.id = id; self.ok = ok; self.avgFps = avgFps; self.avgMs = avgMs; self.p95Ms = p95Ms; self.low1Fps = low1Fps
            self.submitMs = submitMs; self.drawsPerFrame = drawsPerFrame; self.usPerDraw = usPerDraw; self.bottleneck = bottleneck
            self.metrics = metrics
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.lenient(String.self, .id) ?? "unknown"
            index = c.number(.index).map { Int($0) }
            title = c.lenient(String.self, .title)
            ran = c.lenient(Bool.self, .ran)
            ok = c.lenient(Bool.self, .ok)
            error = c.lenient(String.self, .error)
            frames = c.number(.frames).map { Int($0) }
            seconds = c.number(.seconds)
            avgFps = c.number(.avgFps)
            avgMs = c.number(.avgMs)
            medianMs = c.number(.medianMs)
            p95Ms = c.number(.p95Ms)
            low1Fps = c.number(.low1Fps)
            submitMs = c.number(.submitMs)
            drawsPerFrame = c.number(.drawsPerFrame).map { Int($0) }
            kdrawsPerSec = c.number(.kdrawsPerSec)
            usPerDraw = c.number(.usPerDraw)
            bottleneck = c.lenient(String.self, .bottleneck)
            metrics = (c.lenient([String: Double].self, .metrics) ?? [:]).filter { $0.value.isFinite }
        }

        var succeeded: Bool { ok == true }
        func metric(_ key: String) -> Double? { metrics[key] }
        /// CPU submit share of the frame (0...1).
        var cpuShare: Double? {
            guard let s = submitMs, let a = avgMs, a > 0 else { return nil }
            return min(1, max(0, s / a))
        }
    }

    struct Summary: Codable, Equatable {
        var bottleneck: String?
        var score: Double?
        var notes: [String]?
        init(bottleneck: String? = nil, score: Double? = nil, notes: [String]? = nil) {
            self.bottleneck = bottleneck; self.score = score; self.notes = notes
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            bottleneck = c.lenient(String.self, .bottleneck)
            score = c.number(.score)
            notes = c.lenient([String].self, .notes)
        }
    }

    var tool: String?
    var version: String?
    var build: Int?
    var timestamp: String?
    var label: String?
    var completed: Bool?
    var quick: Bool?
    var totalSeconds: Double?
    var resolution: Resolution?
    var adapter: String?
    var shaderCompiler: String?
    var cpuCount: Int?
    var env: Env?
    var stages: [Stage]
    var summary: Summary?

    enum CodingKeys: String, CodingKey {
        case tool, version, build, timestamp, label, completed, quick
        case totalSeconds = "total_seconds", resolution, adapter, shaderCompiler = "shader_compiler", cpuCount = "cpu_count"
        case env, stages, summary
    }

    init(stages: [Stage], resolution: Resolution? = nil, env: Env? = nil, summary: Summary? = nil, label: String? = nil) {
        self.tool = "MDeckBench"; self.stages = stages; self.resolution = resolution; self.env = env; self.summary = summary
        self.label = label; self.completed = true
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool = c.lenient(String.self, .tool)
        version = c.lenient(String.self, .version)
        build = c.number(.build).map { Int($0) }
        timestamp = c.lenient(String.self, .timestamp)
        label = c.lenient(String.self, .label)
        completed = c.lenient(Bool.self, .completed)
        quick = c.lenient(Bool.self, .quick)
        totalSeconds = c.number(.totalSeconds)
        resolution = c.lenient(Resolution.self, .resolution)
        adapter = c.lenient(String.self, .adapter)
        shaderCompiler = c.lenient(String.self, .shaderCompiler)
        cpuCount = c.number(.cpuCount).map { Int($0) }
        env = c.lenient(Env.self, .env)
        // a single unreadable stage is dropped, not the whole report
        if var list = try? c.nestedUnkeyedContainer(forKey: .stages) {
            var out: [Stage] = []
            while !list.isAtEnd {
                if let s = try? list.decode(Stage.self) { out.append(s) }
                else if (try? list.decode(EmptyDecodable.self)) == nil { break }
            }
            stages = out
        } else {
            stages = []
        }
        summary = c.lenient(Summary.self, .summary)
    }

    private struct EmptyDecodable: Decodable {}

    func stage(_ id: String) -> Stage? { stages.first { $0.id == id } }
    var pixelCount: Double { Double((resolution?.width ?? 0) * (resolution?.height ?? 0)) }
    var resolutionText: String {
        guard let w = resolution?.width, let h = resolution?.height, w > 0, h > 0 else { return "?" }
        return "\(w)×\(h)"
    }
}

// MARK: - Launch configuration (the page's A/B options)

struct BenchmarkLaunchConfig: Codable, Equatable {
    enum Upscale: String, Codable, CaseIterable { case off, metalfx, fsr1 }
    enum FrameGen: String, Codable, CaseIterable { case off, auto, adaptive, aiAdaptive }
    enum VRR: String, Codable, CaseIterable { case off, auto, balanced, performance }

    var resolution = "1280x720"
    var upscale = Upscale.off
    var frameGen = FrameGen.off
    var vrr = VRR.off
    var fastMath = false
    var tsoOff = false
    var maxLatency = 2
    var probes = false
    var quick = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try c.decodeIfPresent(String.self, forKey: .resolution) ?? "1280x720"
        upscale = try c.decodeIfPresent(Upscale.self, forKey: .upscale) ?? .off
        frameGen = try c.decodeIfPresent(FrameGen.self, forKey: .frameGen) ?? .off
        vrr = try c.decodeIfPresent(VRR.self, forKey: .vrr) ?? .off
        fastMath = try c.decodeIfPresent(Bool.self, forKey: .fastMath) ?? false
        tsoOff = try c.decodeIfPresent(Bool.self, forKey: .tsoOff) ?? false
        maxLatency = try c.decodeIfPresent(Int.self, forKey: .maxLatency) ?? 2
        probes = try c.decodeIfPresent(Bool.self, forKey: .probes) ?? false
        quick = try c.decodeIfPresent(Bool.self, forKey: .quick) ?? false
    }

    static let resolutions = ["1280x720", "960x540", "1920x1080"]

    /// Short tag for history rows, e.g. "720p · MetalFX 1.5× · FastMath".
    var label: String {
        var tags: [String] = []
        let h = resolution.split(separator: "x").last.map(String.init) ?? resolution
        tags.append(h + "p")
        switch upscale {
        case .metalfx: tags.append("MetalFX 1.5×")
        case .fsr1: tags.append("FSR 1")
        case .off: break
        }
        switch frameGen {
        case .auto: tags.append("Auto FG")
        case .adaptive: tags.append("GPU FG")
        case .aiAdaptive: tags.append("ANE FG")
        case .off: break
        }
        switch vrr {
        case .auto: tags.append("VRR Auto")
        case .balanced: tags.append("VRR 85%")
        case .performance: tags.append("VRR 75%")
        case .off: break
        }
        if fastMath { tags.append("FastMath") }
        if tsoOff { tags.append("TSO=0") }
        tags.append("Lat\(maxLatency)")
        if probes { tags.append("Probes") }
        if quick { tags.append("Quick") }
        return tags.joined(separator: " · ")
    }

    /// ASCII-only, space-free label handed to MDeckBench.exe (--label).
    var exeLabel: String {
        label.replacingOccurrences(of: " · ", with: "_").replacingOccurrences(of: "×", with: "x")
            .replacingOccurrences(of: " ", with: "")
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || "._=-".contains($0)) }
    }

    /// The game's own config lines (madeira.cfg syntax) this run exports.
    var configLines: [String] {
        [
            "env.MADEIRA_DXMT_FASTMATH = \(fastMath ? 1 : 0)",
            "env.FEX_TSOENABLED = \(tsoOff ? 0 : 1)",
            "env.MADEIRA_D3D11_MAX_LATENCY = \(maxLatency)",
            "env.MADEIRA_PROBES = \(probes ? "light" : "0")",
            "env.MADEIRA_FRAME_STATS = \(probes ? 1 : 0)",
        ]
    }

    var arguments: String {
        var a = ["--auto-exit"]
        if quick { a.append("--quick") }
        let l = exeLabel
        if !l.isEmpty { a += ["--label", l] }
        return a.joined(separator: " ")
    }

    var frameGenerationModeKey: String? {
        switch frameGen {
        case .off: return nil
        case .auto: return "auto"
        case .adaptive: return "adaptive"
        case .aiAdaptive: return "vt_adaptive"
        }
    }

    var vrrModeKey: String? {
        switch vrr {
        case .off: return nil
        case .auto: return "auto"
        case .balanced: return "balanced"
        case .performance: return "performance"
        }
    }
}

// MARK: - Deployment of the bundled MDeckBench.exe

enum BenchmarkDeployment {
    static let exeName = "MDeckBench.exe"
    static let reportName = "MDeckBench_report.json"
    static let textReportName = "MDeckBench_report.txt"
    /// drive_c-relative path of the deployed program (C:\Tools\MDeckBench.exe).
    static let relativePath = "Tools/MDeckBench.exe"

    static func toolsFolder(drive: URL) -> URL { drive.appendingPathComponent("Tools", isDirectory: true) }
    static func reportURL(drive: URL) -> URL { toolsFolder(drive: drive).appendingPathComponent(reportName) }
    static func textReportURL(drive: URL) -> URL { toolsFolder(drive: drive).appendingPathComponent(textReportName) }

    static var bundledExecutable: URL? { Bundle.main.url(forResource: "MDeckBench", withExtension: "exe") }

    /// Copies `source` to drive_c/Tools/MDeckBench.exe unless an identical copy
    /// is already there. Returns the deployed file.
    @discardableResult
    static func deploy(from source: URL?, drive: URL) throws -> URL {
        guard let source, FileManager.default.fileExists(atPath: source.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: exeName])
        }
        let fm = FileManager.default
        let folder = toolsFolder(drive: drive)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent(exeName)
        if fm.fileExists(atPath: dest.path), fm.contentsEqual(atPath: dest.path, andPath: source.path) { return dest }
        let staging = folder.appendingPathComponent(".\(exeName).\(UUID().uuidString)")
        try fm.copyItem(at: source, to: staging)
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: dest)
        }
        return dest
    }
}

// MARK: - History store

struct BenchmarkHistoryRun: Codable, Equatable, Identifiable {
    var id = UUID()
    var date: Date
    var label: String
    var config: BenchmarkLaunchConfig?
    var report: FullStackReport
}

struct BenchmarkPendingRun: Codable, Equatable {
    var date: Date
    var config: BenchmarkLaunchConfig
    var previousReportDate: Date?
    var previousReportTimestamp: String?
}

struct BenchmarkHistoryFile: Codable, Equatable {
    var version = 1
    var latestNative: NativeBenchmarkReport?
    var runs: [BenchmarkHistoryRun] = []
    var pending: BenchmarkPendingRun?
    var lastConfig: BenchmarkLaunchConfig?
}

/// Documents/mdeck-benchmark-history.json: the latest native run, the last
/// ten full-stack runs and the run that was just started. No UserDefaults.
final class BenchmarkReportStore {
    static let maxRuns = 10
    static let fileName = "mdeck-benchmark-history.json"

    let historyURL: URL
    let drive: URL
    private(set) var file = BenchmarkHistoryFile()

    static var defaultHistoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(fileName)
    }

    init(historyURL: URL = BenchmarkReportStore.defaultHistoryURL, drive: URL) {
        self.historyURL = historyURL
        self.drive = drive
        load()
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// nil for anything that is not an MDeckBench report object.
    static func parseReport(_ data: Data) -> FullStackReport? {
        guard let object = try? JSONSerialization.jsonObject(with: data), object is [String: Any],
              let report = try? decoder.decode(FullStackReport.self, from: data) else { return nil }
        guard report.tool == "MDeckBench" || !report.stages.isEmpty else { return nil }
        return report
    }

    /// The report MDeckBench.exe last wrote, with its modification date.
    func latestReport() -> (report: FullStackReport, date: Date)? {
        let url = BenchmarkDeployment.reportURL(drive: drive)
        guard let data = try? Data(contentsOf: url), let report = Self.parseReport(data) else { return nil }
        let date = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date.distantPast
        return (report, date)
    }

    func load() {
        guard let data = try? Data(contentsOf: historyURL),
              let decoded = try? Self.decoder.decode(BenchmarkHistoryFile.self, from: data) else {
            file = BenchmarkHistoryFile()
            return
        }
        file = decoded
        if file.runs.count > Self.maxRuns { file.runs = Array(file.runs.suffix(Self.maxRuns)) }
    }

    func save() {
        guard let data = try? Self.encoder.encode(file) else { return }
        try? FileManager.default.createDirectory(at: historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: historyURL, options: .atomic)
    }

    var runs: [BenchmarkHistoryRun] { file.runs }
    var latestNative: NativeBenchmarkReport? { file.latestNative }
    var pending: BenchmarkPendingRun? { file.pending }
    var lastConfig: BenchmarkLaunchConfig { file.lastConfig ?? BenchmarkLaunchConfig() }

    func recordNative(_ report: NativeBenchmarkReport) {
        file.latestNative = report
        save()
    }

    func markPending(_ config: BenchmarkLaunchConfig, at date: Date = Date()) {
        let prev = latestReport()
        file.pending = BenchmarkPendingRun(
            date: date,
            config: config,
            previousReportDate: prev?.date,
            previousReportTimestamp: prev?.report.timestamp
        )
        file.lastConfig = config
        save()
    }

    @discardableResult
    func append(_ report: FullStackReport, config: BenchmarkLaunchConfig?, date: Date) -> BenchmarkHistoryRun {
        let label = config?.label ?? report.label.flatMap { $0.isEmpty ? nil : $0 } ?? report.resolutionText
        let run = BenchmarkHistoryRun(date: date, label: label, config: config, report: report)
        file.runs.append(run)
        if file.runs.count > Self.maxRuns { file.runs.removeFirst(file.runs.count - Self.maxRuns) }
        save()
        return run
    }

    /// After a full-stack run: the report written since the run started goes
    /// into the history once (with the run's options), and the pending mark
    /// is cleared. Returns the new run, if any.
    @discardableResult
    func ingestPendingIfReady() -> BenchmarkHistoryRun? {
        guard let pending = file.pending, let latest = latestReport() else { return nil }
        // 2 s of slack for file-system timestamp granularity
        guard latest.date.timeIntervalSince(pending.date) >= -2 else { return nil }
        // Guard against re-ingesting the pre-launch report if a back-to-back run aborted before writing.
        if let prevDate = pending.previousReportDate {
            let timestampChanged = pending.previousReportTimestamp != nil && latest.report.timestamp != pending.previousReportTimestamp
            if latest.date <= prevDate && !timestampChanged { return nil }
        }
        file.pending = nil
        return append(latest.report, config: pending.config, date: latest.date)
    }

    func clearHistory() {
        file.runs.removeAll()
        file.pending = nil
        save()
    }
}

// MARK: - Diagnosis

/// Native vs full-stack numbers and what they mean, in the app's language.
struct BenchmarkDiagnosis: Equatable {
    struct Comparison: Equatable, Identifiable {
        var id: String
        var title: String
        var native: Double?
        var fullStack: Double?
        var unit: String
        /// fullStack / native for times, native / fullStack for rates (>1 = slower through the stack).
        var factor: Double?
        var extraMs: Double?
        var isRate: Bool = false
    }

    var comparisons: [Comparison] = []
    /// Stage 2 CPU submit vs native encode of the same 4,000 draws.
    var drawOverheadMs: Double?
    var drawOverheadFactor: Double?
    var churnOverheadMs: Double?
    var churnOverheadFactor: Double?
    /// Full-stack µs per draw, same-state vs churn; a ratio near 1 means re-binding identical state costs as much as real changes.
    var sameStateUsPerDraw: Double?
    var churnUsPerDraw: Double?
    var redundantStateRatio: Double?
    /// Upper estimate of what perfect dedup of the 5 redundant binds per draw saves in Stage 2 (ms per frame).
    var dedupSavingMs: Double?
    var fp16Speedup: Double?
    var fp16GainPercent: Double?
    var aluTranslationFactor: Double?
    var bandwidthRatio: Double?
    var sceneCPUShare: Double?
    var sceneBottleneck: String?
    var sceneLow1Fps: Double?
    var sceneP95Ms: Double?
    var verdict: String = ""
    var advice: [String] = []

    static let redundantBindsPerDraw = 5.0

    static func analyze(native: NativeBenchmarkReport?, full: FullStackReport?) -> BenchmarkDiagnosis {
        var d = BenchmarkDiagnosis()
        let same = full?.stage("draw_same_state").flatMap { $0.succeeded ? $0 : nil }
        let churn = full?.stage("draw_state_churn").flatMap { $0.succeeded ? $0 : nil }
        let alu = full?.stage("gpu_alu_heavy").flatMap { $0.succeeded ? $0 : nil }
        let bw = full?.stage("gpu_bandwidth").flatMap { $0.succeeded ? $0 : nil }
        let scene = full?.stage("scene_3d_mixed").flatMap { $0.succeeded ? $0 : nil }
        let pixelRatio: Double = {
            guard let full, full.pixelCount > 0 else { return 1 }
            return full.pixelCount / Double(MadeiraNativeBenchmark.width * MadeiraNativeBenchmark.height)
        }()

        if let n = native, n.sameStateCPUms > 0, let s = same?.submitMs {
            d.drawOverheadMs = s - n.sameStateCPUms
            d.drawOverheadFactor = s / n.sameStateCPUms
        }
        if let n = native, n.churnCPUms > 0, let c = churn?.submitMs {
            d.churnOverheadMs = c - n.churnCPUms
            d.churnOverheadFactor = c / n.churnCPUms
        }
        d.sameStateUsPerDraw = same?.usPerDraw ?? same.flatMap { s in s.submitMs.flatMap { ms in (s.drawsPerFrame ?? 0) > 0 ? ms * 1000 / Double(s.drawsPerFrame!) : nil } }
        d.churnUsPerDraw = churn?.usPerDraw ?? churn.flatMap { s in s.submitMs.flatMap { ms in (s.drawsPerFrame ?? 0) > 0 ? ms * 1000 / Double(s.drawsPerFrame!) : nil } }
        if let a = d.sameStateUsPerDraw, let b = d.churnUsPerDraw, b > 0 { d.redundantStateRatio = a / b }
        if let s = same?.submitMs {
            let floor = native?.sameStateCPUms ?? 0
            let calls = redundantBindsPerDraw + 1
            d.dedupSavingMs = max(0, s - floor) * redundantBindsPerDraw / calls
        }
        if let n = native, n.aluFP32ms > 0, n.aluFP16ms > 0 {
            d.fp16Speedup = n.fp16Speedup
            d.fp16GainPercent = (1 - n.aluFP16ms / n.aluFP32ms) * 100
        }
        if let n = native, n.aluFP32ms > 0, let ms = alu?.avgMs, ms > 0 {
            d.aluTranslationFactor = ms / (n.aluFP32ms * pixelRatio)
        }
        if let n = native, n.bandwidthGBs > 0, let g = bw?.metric("gbps"), g > 0 {
            d.bandwidthRatio = n.bandwidthGBs / g
        }
        if let scene {
            d.sceneCPUShare = scene.cpuShare
            d.sceneBottleneck = scene.bottleneck
            d.sceneLow1Fps = scene.low1Fps
            d.sceneP95Ms = scene.p95Ms
        }

        // side-by-side rows
        func row(_ id: String, _ title: String, _ native: Double?, _ full: Double?, _ unit: String, rate: Bool = false) {
            var factor: Double?
            if let n = native, let f = full, n > 0, f > 0 { factor = rate ? n / f : f / n }
            let extra: Double? = (!rate && native != nil && full != nil) ? full! - native! : nil
            d.comparisons.append(Comparison(id: id, title: title, native: native, fullStack: full, unit: unit, factor: factor, extraMs: extra, isRate: rate))
        }
        row("same", L("4,000 same-state draws (CPU)"), native.map { $0.sameStateCPUms }, same?.submitMs, "ms")
        row("churn", L("3,000 state-churn draws (CPU)"), native.map { $0.churnCPUms }, churn?.submitMs, "ms")
        row("alu", L("Ray-march ALU (GPU)"), native.map { $0.aluFP32ms * pixelRatio }, alu?.avgMs, "ms")
        row("bandwidth", L("Texture bandwidth"), native.map { $0.bandwidthGBs }, bw?.metric("gbps"), "GB/s", rate: true)

        // verdict + advice
        let share = d.sceneCPUShare
        let bottleneck = scene?.bottleneck ?? full?.summary?.bottleneck
        switch bottleneck {
        case "cpu": d.verdict = L("Bottleneck: CPU (FEX translation + D3D11 submission)")
        case "gpu": d.verdict = L("Bottleneck: GPU (shading / fill rate)")
        case "balanced": d.verdict = L("Bottleneck: balanced between CPU and GPU")
        default: d.verdict = full == nil ? L("Run the full-stack benchmark to diagnose the bottleneck.") : L("Bottleneck: unknown (the 3D scene stage did not finish)")
        }
        if let share { d.verdict += " · " + LF("CPU submit %.0f%% of the frame", share * 100) }

        let env = full?.env
        if bottleneck == "cpu" {
            d.advice.append(L("Lower draw-call heavy settings first (view distance, shadows, crowds): every draw pays the FEX + DXMT translation."))
            if env?.tso != "0" { d.advice.append(L("Try FEX TSO=0 for this game (switch it back if it becomes unstable).")) }
            if (env?.maxLatency ?? 2) < 3 { d.advice.append(L("A 3-frame latency limit lets the CPU run further ahead.")) }
        } else if bottleneck == "gpu" {
            d.advice.append(L("Lower the resolution or turn on MetalFX 1.5× upscaling."))
            if env?.fastmath != true { d.advice.append(L("Turn on DXMT FastMath for cheaper shader math.")) }
        } else if bottleneck == "balanced" {
            d.advice.append(L("Frame generation (GPU or AI adaptive 120 Hz) gives the most headroom."))
        }
        if let f = d.drawOverheadFactor, f > 3, let ms = d.drawOverheadMs {
            d.advice.append(LF("DXMT draw-call translation is %.1f× native (+%.1f ms per 4,000 draws).", f, ms))
        }
        if let r = d.redundantStateRatio, r > 0.7, let save = d.dedupSavingMs {
            d.advice.append(LF("Re-binding identical state costs %.0f%% of a real state change: dedup in winemetal_unix.c could save up to %.1f ms per frame.", r * 100, save))
        }
        if let g = d.fp16GainPercent, g >= 15 {
            d.advice.append(LF("FP16 shaders run %.0f%% faster on this GPU: a half-precision DXMT shader path has real potential.", g))
        }
        if let ane = native?.ane.first(where: { $0.width == 1280 && $0.runs > 0 }), ane.avgMs > 12 {
            d.advice.append(LF("ANE needs %.1f ms per 720p interpolation: use AI frame generation at 960×540.", ane.avgMs))
        } else if let ane = native?.ane.first(where: { $0.runs > 0 }), ane.avgMs > 0, bottleneck != "cpu" {
            d.advice.append(LF("ANE interpolation takes %.1f ms: AI adaptive 120 Hz frame generation is viable.", ane.avgMs))
        }
        return d
    }
}

// MARK: - SwiftUI page

#if canImport(UIKit)

extension BenchmarkLaunchConfig {
    /// The library entry that starts C:\Tools\MDeckBench.exe directly (no
    /// desktop), uncapped, with this run's display, upscaling, frame
    /// generation and environment options.
    func libraryEntry() -> LibraryEntry {
        var e = LibraryEntry(title: "MDeckBench", relativePath: BenchmarkDeployment.relativePath, bits: 64)
        e.id = Self.entryID
        e.arguments = arguments
        e.resolution = resolution
        e.fpsMode = 2
        e.launchMode = "direct"
        e.performance = probes
        e.graphicsAPI = "Direct3D 11"
        switch upscale {
        case .off: e.metalFXUpscale = nil; e.upscaleBackend = nil
        case .metalfx: e.metalFXUpscale = 1.5; e.upscaleBackend = "metalfx"
        case .fsr1: e.metalFXUpscale = 1.5; e.upscaleBackend = "fsr1"
        }
        e.frameGeneration = frameGen == .off ? nil : true
        e.frameGenerationMode = frameGenerationModeKey
        e.vrrMode = vrrModeKey
        e.config = configLines.joined(separator: "\n")
        return e
    }

    static let entryID = UUID(uuidString: "4D44454B-4245-4E43-8800-000000000128")!
}

@MainActor
final class BenchmarkPageModel: ObservableObject {
    @Published var config = BenchmarkLaunchConfig()
    @Published var nativeRunning = false
    @Published var nativeProgress = NativeBenchmarkProgress(step: "", fraction: 0)
    @Published var native: NativeBenchmarkReport?
    @Published var latest: FullStackReport?
    @Published var latestDate: Date?
    @Published var history: [BenchmarkHistoryRun] = []
    @Published var message: String?
    @Published var compare: [UUID] = []

    private var store: BenchmarkReportStore?
    private var task: Task<Void, Never>?

    func load() {
        let store = BenchmarkReportStore(drive: LibraryEntry.hostDrive)
        self.store = store
        if let run = store.ingestPendingIfReady() {
            message = LF("Full-stack run \"%@\" added to the history.", run.label)
        }
        config = store.lastConfig
        native = store.latestNative
        history = store.runs
        if let latest = store.latestReport() {
            self.latest = latest.report
            latestDate = latest.date
        }
    }

    var diagnosis: BenchmarkDiagnosis { BenchmarkDiagnosis.analyze(native: native, full: latest) }

    func runNative() {
        guard !nativeRunning else { return }
        guard let engine = MadeiraNativeBenchmark() else {
            message = L("Metal is not available on this device.")
            return
        }
        nativeRunning = true
        message = nil
        nativeProgress = NativeBenchmarkProgress(step: L("Preparing…"), fraction: 0)
        let sink: @Sendable (NativeBenchmarkProgress) -> Void = { [weak self] p in
            Task { @MainActor in self?.nativeProgress = p }
        }
        task = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () throws -> NativeBenchmarkReport in
                try await engine.run(progress: sink)
            }
            let outcome = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self else { return }
            self.nativeRunning = false
            switch outcome {
            case .success(let report):
                self.native = report
                self.store?.recordNative(report)
                LogStore.shared.log("[benchmark] native done: draws4k cpu=\(String(format: "%.2f", report.sameStateCPUms))ms fp32=\(String(format: "%.2f", report.aluFP32ms))ms fp16=\(String(format: "%.2f", report.aluFP16ms))ms bw=\(String(format: "%.1f", report.bandwidthGBs))GB/s")
            case .failure(let error):
                self.message = error is CancellationError ? L("Native benchmark cancelled.") : LF("Native benchmark failed: %@", String(describing: error))
            }
        }
    }

    func cancelNative() {
        task?.cancel()
    }

    /// Deploys MDeckBench.exe and returns the entry to start, or nil with a message.
    func prepareFullStack() -> LibraryEntry? {
        do {
            let exe = try BenchmarkDeployment.deploy(from: BenchmarkDeployment.bundledExecutable, drive: LibraryEntry.hostDrive)
            store?.markPending(config)
            LogStore.shared.log("[benchmark] full-stack launch \(exe.lastPathComponent) args=\(config.arguments) cfg=\(config.configLines.joined(separator: "; "))")
            return config.libraryEntry()
        } catch {
            message = LF("MDeckBench.exe could not be prepared: %@", error.localizedDescription)
            return nil
        }
    }

    func clearHistory() {
        store?.clearHistory()
        history = []
        compare = []
    }

    func toggleCompare(_ id: UUID) {
        if let i = compare.firstIndex(of: id) { compare.remove(at: i) }
        else {
            compare.append(id)
            if compare.count > 2 { compare.removeFirst() }
        }
    }

    func compareLatestTwo() {
        compare = Array(history.suffix(2).map(\.id))
    }

    var comparedRuns: (BenchmarkHistoryRun, BenchmarkHistoryRun)? {
        let runs = compare.compactMap { id in history.first { $0.id == id } }.sorted { $0.date < $1.date }
        return runs.count == 2 ? (runs[0], runs[1]) : nil
    }
}

/// Library › Desktop tools › Performance benchmark.
struct MadeiraBenchmarkSheet: View {
    var onLaunch: (LibraryEntry) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = BenchmarkPageModel()
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let message = model.message {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                    }
                    fullStackCard
                    nativeCard
                    comparisonCard
                    if let latest = model.latest { fullStackReportCard(latest) }
                    if let native = model.native { nativeReportCard(native) }
                    historyCard
                }
                .padding(20)
                .frame(maxWidth: 980)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(L("Performance benchmark"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done")) { model.cancelNative(); dismiss() }
                }
            }
        }
        .onAppear { model.load() }
        .onDisappear { model.cancelNative() }
        .alert(L("Clear benchmark history?"), isPresented: $confirmClear) {
            Button(L("Clear"), role: .destructive) { model.clearHistory() }
            Button(L("Cancel"), role: .cancel) {}
        }
    }

    // MARK: cards

    private func card<Content: View>(_ title: String, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: symbol).font(.headline)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var fullStackCard: some View {
        card(L("Full-stack benchmark (Windows x64 MDeckBench.exe)"), symbol: "cpu") {
            Text(L("Runs 6 stages through FEX → Wine → DXMT → Metal: CPU, 4,000 / 3,000 draw calls, GPU ALU, bandwidth and a 3D scene. About 30 s; the report opens here when you come back."))
                .font(.footnote).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 12)], alignment: .leading, spacing: 10) {
                Picker(L("Resolution"), selection: $model.config.resolution) {
                    ForEach(BenchmarkLaunchConfig.resolutions, id: \.self) { Text($0.replacingOccurrences(of: "x", with: "×")).tag($0) }
                }
                Picker(L("Upscaling"), selection: $model.config.upscale) {
                    Text(L("Off")).tag(BenchmarkLaunchConfig.Upscale.off)
                    Text(verbatim: "MetalFX 1.5×").tag(BenchmarkLaunchConfig.Upscale.metalfx)
                    Text(verbatim: "FSR 1").tag(BenchmarkLaunchConfig.Upscale.fsr1)
                }
                Picker(L("Frame generation"), selection: $model.config.frameGen) {
                    Text(L("Off")).tag(BenchmarkLaunchConfig.FrameGen.off)
                    Text(L("Smart Auto 120Hz")).tag(BenchmarkLaunchConfig.FrameGen.auto)
                    Text(L("GPU adaptive 120 Hz")).tag(BenchmarkLaunchConfig.FrameGen.adaptive)
                    Text(L("AI adaptive 120 Hz (ANE)")).tag(BenchmarkLaunchConfig.FrameGen.aiAdaptive)
                }
                Picker(L("Dynamic rendering rate (VRR)"), selection: $model.config.vrr) {
                    Text(L("Off")).tag(BenchmarkLaunchConfig.VRR.off)
                    Text(L("Smart Auto")).tag(BenchmarkLaunchConfig.VRR.auto)
                    Text(L("Balanced (85%)")).tag(BenchmarkLaunchConfig.VRR.balanced)
                    Text(L("Performance (75%)")).tag(BenchmarkLaunchConfig.VRR.performance)
                }
                Picker(L("Frame latency limit"), selection: $model.config.maxLatency) {
                    Text(L("2 frames")).tag(2)
                    Text(L("3 frames")).tag(3)
                }
                Toggle(L("DXMT FastMath"), isOn: $model.config.fastMath)
                Toggle(L("FEX TSO=0 (experimental)"), isOn: $model.config.tsoOff)
                Toggle(L("Performance probes"), isOn: $model.config.probes)
                Toggle(L("Quick mode (--quick)"), isOn: $model.config.quick)
            }
            Text(model.config.label).font(.caption.monospaced()).foregroundStyle(.secondary)
            Button {
                if let entry = model.prepareFullStack() { onLaunch(entry) }
            } label: {
                Label(L("Run full-stack benchmark (MDeckBench.exe)"), systemImage: "play.fill")
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.nativeRunning)
        }
    }

    private var nativeCard: some View {
        card(L("Native hardware benchmark (Metal + ANE)"), symbol: "bolt.horizontal") {
            Text(L("Measures this device directly, without FEX, Wine or DXMT: Metal draw calls, FP32 vs FP16 shading, texture bandwidth and ANE frame interpolation at 960×540 and 1280×720."))
                .font(.footnote).foregroundStyle(.secondary)
            if model.nativeRunning {
                ProgressView(value: model.nativeProgress.fraction) { Text(model.nativeProgress.step).font(.footnote) }
                Button(role: .cancel) { model.cancelNative() } label: { Text(L("Cancel")).frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
            } else {
                Button { model.runNative() } label: {
                    Label(L("Run native hardware test (Metal + ANE)"), systemImage: "speedometer")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var comparisonCard: some View {
        let d = model.diagnosis
        return card(L("Native vs full-stack & bottleneck diagnosis"), symbol: "stethoscope") {
            Text(d.verdict).font(.subheadline.weight(.semibold))
            if model.native == nil || model.latest == nil {
                Text(L("Run both benchmarks to compare native Metal with the translated stack.")).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(d.comparisons) { c in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(c.title).font(.footnote.weight(.medium))
                        Spacer()
                        if let f = c.factor {
                            let badge = c.isRate
                                ? LF("%.0f%% of native", (1.0 / f) * 100.0)
                                : LF("%.1f× native", f)
                            Text(badge).font(.footnote.monospacedDigit()).foregroundStyle(f > 2 ? .orange : .secondary)
                        }
                    }
                    let maxValue = max(c.native ?? 0, c.fullStack ?? 0, 0.0001)
                    barRow(L("Native"), c.native, maxValue, c.unit, .green)
                    barRow(L("FEX + DXMT"), c.fullStack, maxValue, c.unit, .orange)
                    if let extra = c.extraMs, c.unit == "ms" {
                        Text(LF("Translation overhead: %+.2f ms", extra)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let share = d.sceneCPUShare {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("3D scene frame split")).font(.footnote.weight(.medium))
                    GeometryReader { geo in
                        HStack(spacing: 0) {
                            Rectangle().fill(Color.orange).frame(width: geo.size.width * share)
                            Rectangle().fill(Color.blue)
                        }
                    }
                    .frame(height: 10).clipShape(Capsule())
                    Text(LF("CPU submit %.0f%% · GPU / wait %.0f%%", share * 100, (1 - share) * 100)).font(.caption).foregroundStyle(.secondary)
                    if let low = d.sceneLow1Fps, let p95 = d.sceneP95Ms {
                        Text(LF("1%% low %.1f FPS · P95 %.2f ms", low, p95)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let r = d.redundantStateRatio, let a = d.sameStateUsPerDraw, let b = d.churnUsPerDraw {
                Text(LF("Draw cost: %.2f µs same-state vs %.2f µs state-churn (%.0f%%)", a, b, r * 100)).font(.caption).foregroundStyle(.secondary)
            }
            if !d.advice.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Suggestions")).font(.footnote.weight(.semibold))
                    ForEach(d.advice, id: \.self) { a in
                        Label(a, systemImage: "lightbulb").font(.footnote)
                    }
                }
            }
        }
    }

    private func barRow(_ title: String, _ value: Double?, _ maxValue: Double, _ unit: String, _ color: Color) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).frame(width: 84, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(color).frame(width: value.map { max(2, geo.size.width * CGFloat($0 / maxValue)) } ?? 0)
                }
            }
            .frame(height: 8)
            Text(value.map { String(format: "%.2f %@", $0, unit) } ?? "—").font(.caption.monospacedDigit()).frame(width: 96, alignment: .trailing)
        }
    }

    private func stageName(_ id: String) -> String {
        switch id {
        case "cpu_fex": return L("FEX CPU & memory ordering")
        case "draw_same_state": return L("4,000 same-state draws")
        case "draw_state_churn": return L("3,000 state-churn draws")
        case "gpu_alu_heavy": return L("GPU ALU heavy")
        case "gpu_bandwidth": return L("GPU texture bandwidth")
        case "scene_3d_mixed": return L("3D scene (2,000 draws)")
        default: return id
        }
    }

    private func fullStackReportCard(_ r: FullStackReport) -> some View {
        card(L("Latest full-stack report"), symbol: "doc.text.magnifyingglass") {
            Text([r.resolutionText, r.label ?? "", model.latestDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? ""]
                .filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            if r.completed == false { Text(L("The run was interrupted; some stages are missing.")).font(.caption).foregroundStyle(.orange) }
            let maxFps = r.stages.filter { $0.id != "cpu_fex" }.compactMap(\.avgFps).max() ?? 1
            ForEach(r.stages) { s in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(stageName(s.id)).font(.footnote.weight(.medium))
                        Spacer()
                        if let b = s.bottleneck, s.id != "cpu_fex", s.succeeded { Text(b.uppercased()).font(.caption2.weight(.bold)).foregroundStyle(b == "cpu" ? .orange : .blue) }
                    }
                    if !s.succeeded {
                        Text(LF("Failed: %@", s.error ?? "")).font(.caption).foregroundStyle(.red)
                    } else if s.id == "cpu_fex" {
                        Text(LF("RMW %.2f ns · chase %.0f ns · stream %.1f GB/s · prep 4k %.2f ms · %.0f threads ×%.2f",
                                s.metric("rmw_ns") ?? 0, s.metric("chase_ns") ?? 0, s.metric("stream_gbs") ?? 0,
                                s.metric("prep_4k_ms") ?? 0, s.metric("mt_threads") ?? 0, s.metric("mt_scaling") ?? 0))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.08))
                                Capsule().fill(s.bottleneck == "cpu" ? Color.orange : Color.blue)
                                    .frame(width: max(2, geo.size.width * CGFloat((s.avgFps ?? 0) / maxFps)))
                            }
                        }
                        .frame(height: 8)
                        Text(LF("%.1f FPS · 1%% low %.1f · P95 %.2f ms · %.2f ms · submit %.2f ms", s.avgFps ?? 0, s.low1Fps ?? 0,
                                s.p95Ms ?? 0, s.avgMs ?? 0, s.submitMs ?? 0))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func nativeReportCard(_ n: NativeBenchmarkReport) -> some View {
        card(L("Native hardware report"), symbol: "memorychip") {
            Text(verbatim: "\(n.device) · \(n.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
            Text(LF("Draws: 4,000 same-state %.2f ms CPU / %.2f ms GPU · 3,000 churn %.2f ms CPU / %.2f ms GPU",
                    n.sameStateCPUms, n.sameStateGPUms, n.churnCPUms, n.churnGPUms)).font(.caption.monospacedDigit())
            Text(LF("ALU 1280×720: FP32 %.2f ms · FP16 %.2f ms · FP16 speed-up %.2f×", n.aluFP32ms, n.aluFP16ms, n.fp16Speedup))
                .font(.caption.monospacedDigit())
            Text(LF("Bandwidth: %.2f ms · %.1f GB/s", n.bandwidthMs, n.bandwidthGBs)).font(.caption.monospacedDigit())
            ForEach(n.ane) { a in
                if a.runs > 0 {
                    Text(LF("ANE %@: load %.0f ms · avg %.2f ms · P95 %.2f ms", a.label, a.loadMs, a.avgMs, a.p95Ms)).font(.caption.monospacedDigit())
                } else {
                    Text(LF("ANE %@: unavailable (%@)", a.label, a.error ?? "")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if !n.errors.isEmpty { Text(n.errors.joined(separator: "\n")).font(.caption2).foregroundStyle(.red) }
        }
    }

    private var historyCard: some View {
        card(L("A/B history"), symbol: "clock.arrow.circlepath") {
            if model.history.isEmpty {
                Text(L("Full-stack runs appear here (the last 10 are kept).")).font(.footnote).foregroundStyle(.secondary)
            } else {
                HStack {
                    Button(L("Compare latest two")) { model.compareLatestTwo() }.disabled(model.history.count < 2)
                    Spacer()
                    Button(L("Clear history"), role: .destructive) { confirmClear = true }
                }
                .font(.footnote)
                ForEach(model.history.reversed()) { run in
                    Button { model.toggleCompare(run.id) } label: {
                        HStack {
                            Image(systemName: model.compare.contains(run.id) ? "checkmark.circle.fill" : "circle")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(run.label).font(.footnote.weight(.medium))
                                Text(run.date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let fps = run.report.stage("scene_3d_mixed")?.avgFps {
                                Text(LF("3D %.1f FPS", fps)).font(.caption.monospacedDigit())
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                if let pair = model.comparedRuns { compareTable(pair.0, pair.1) }
            }
        }
    }

    private func compareTable(_ a: BenchmarkHistoryRun, _ b: BenchmarkHistoryRun) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(LF("A: %@  →  B: %@", a.label, b.label)).font(.caption.weight(.semibold))
            ForEach(b.report.stages.filter { $0.id != "cpu_fex" }) { sb in
                let fa = a.report.stage(sb.id)?.avgFps ?? 0
                let fb = sb.avgFps ?? 0
                HStack {
                    Text(stageName(sb.id)).font(.caption)
                    Spacer()
                    Text(String(format: "%.1f → %.1f", fa, fb)).font(.caption.monospacedDigit())
                    if fa > 0 {
                        let delta = (fb / fa - 1) * 100
                        Text(String(format: "%+.0f%%", delta)).font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(delta >= 0 ? .green : .red).frame(width: 56, alignment: .trailing)
                    }
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}

#endif
