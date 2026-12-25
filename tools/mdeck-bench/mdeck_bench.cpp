// MDeckBench — mdeck full-stack performance benchmark (Build 128).
//
// A plain Windows x86-64 D3D11 program that runs inside mdeck through the
// whole translation stack (FEX x86-64 JIT -> Wine -> DXMT D3D11 -> Metal ->
// MetalFX / ANE frame generation), with a live on-screen HUD, and writes
// MDeckBench_report.json / MDeckBench_report.txt next to itself.
//
// Six stages (warm-up 0.6 s + 4.0 s measured each; --quick: 0.3 s + 1.2 s):
//   1 cpu_fex           FEX CPU: L1 read-modify-write, DRAM pointer chase,
//                       streaming copy, 4,000-object 4x4 matrix prep, 4-thread scaling
//   2 draw_same_state   4,000 DrawIndexed/frame, identical state re-bound per draw
//   3 draw_state_churn  3,000 DrawIndexed/frame, 2 PSOs x 2 textures x blend/raster
//                       toggles + Map(WRITE_DISCARD) per draw
//   4 gpu_alu_heavy     one full-screen triangle, ray-marched FBM terrain + fog + GGX
//   5 gpu_bandwidth     8 full-screen blended layers x 4 x 512^2 textures
//   6 scene_3d_mixed    perspective 3D city: 2,000 cube draws, depth, lights, motion
//
// Options: --quick  --auto-exit  --width N --height N  --label "text"
//
// HLSL is compiled at run time through d3dcompiler_47.dll (Wine's vkd3d-shader
// on mdeck) and stays inside the SM 4.0 subset that compiles cleanly there and
// converts through DXMT airconv (see mdeck_shaders.h).
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <mmsystem.h>
#include <d3d11.h>
#include <d3dcommon.h>
#include <dxgi.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

#include "mdeck_font8x8.h"
#include "mdeck_shaders.h"

namespace {

constexpr const char* kVersion = "1.0.0";
constexpr int kBuild = 128;
constexpr int kSchema = 1;

constexpr int kSameStateDraws = 4000;
constexpr int kChurnDraws = 3000;
constexpr int kSceneObjects = 2000;
constexpr int kBandwidthLayers = 8;
constexpr int kBandwidthTexSize = 512;
constexpr int kGridCols = 80;
constexpr int kGridRows = 50;
constexpr int kHudMaxVerts = 49152;

// ============================================================== utilities

double g_qpcInv = 0.0;

double nowSec() {
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return double(t.QuadPart) * g_qpcInv;
}

void logLine(const char* fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "[mdeck-bench] %s\n", buf);
    fflush(stderr);
}

std::string fmt(const char* f, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, f);
    vsnprintf(buf, sizeof(buf), f, ap);
    va_end(ap);
    return buf;
}

template <typename T>
void safeRelease(T*& p) {
    if (p) {
        p->Release();
        p = nullptr;
    }
}

std::string envValue(const char* name) {
    char buf[256];
    DWORD n = GetEnvironmentVariableA(name, buf, sizeof(buf));
    if (n == 0 || n >= sizeof(buf)) return std::string();
    return std::string(buf, n);
}

double finiteOr0(double v) { return std::isfinite(v) ? v : 0.0; }

struct Rng {
    uint64_t s;
    explicit Rng(uint64_t seed) : s(seed ? seed : 0x9E3779B97F4A7C15ull) {}
    uint64_t next() {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return s;
    }
    float uniform() { return float(next() >> 40) / float(1ull << 24); }
};

// ============================================================== options & global state

struct Options {
    bool quick = false;
    bool autoExit = false;
    int width = 0;
    int height = 0;
    std::string label;
};

Options g_opt;
std::atomic<bool> g_quit{false};
std::atomic<bool> g_clicked{false};
int g_pendingW = 0;
int g_pendingH = 0;

LRESULT CALLBACK wndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_KEYDOWN:
        if (wp == VK_ESCAPE) g_quit = true;
        return 0;
    case WM_LBUTTONDOWN:
    case WM_RBUTTONDOWN:
        g_clicked = true;
        return 0;
    case WM_SIZE:
        if (wp != SIZE_MINIMIZED) {
            g_pendingW = int(LOWORD(lp));
            g_pendingH = int(HIWORD(lp));
        }
        return 0;
    case WM_CLOSE:
        g_quit = true;
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    default:
        break;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

bool pumpMessages() {
    MSG m;
    while (PeekMessageA(&m, nullptr, 0, 0, PM_REMOVE)) {
        if (m.message == WM_QUIT) g_quit = true;
        TranslateMessage(&m);
        DispatchMessageA(&m);
    }
    return !g_quit;
}

// ============================================================== shader compiler

typedef HRESULT(WINAPI* PfnD3DCompile)(LPCVOID, SIZE_T, LPCSTR, const D3D_SHADER_MACRO*, ID3DInclude*, LPCSTR,
                                       LPCSTR, UINT, UINT, ID3DBlob**, ID3DBlob**);

struct ShaderCompiler {
    HMODULE module = nullptr;
    PfnD3DCompile compileFn = nullptr;
    std::string dllName;

    bool load() {
        const char* names[] = {"d3dcompiler_47.dll", "d3dcompiler_46.dll", "d3dcompiler_43.dll"};
        for (const char* n : names) {
            module = LoadLibraryA(n);
            if (!module) continue;
            FARPROC proc = GetProcAddress(module, "D3DCompile");
            if (proc) {
                compileFn = reinterpret_cast<PfnD3DCompile>(reinterpret_cast<void*>(proc));
                dllName = n;
                return true;
            }
            FreeLibrary(module);
            module = nullptr;
        }
        return false;
    }

    // Returns nullptr and fills `error` (also printed to stderr) on failure.
    ID3DBlob* compile(const char* source, const char* name, const char* profile, std::string& error) {
        error.clear();
        if (!compileFn) {
            error = "D3DCompile unavailable (d3dcompiler_47.dll not loaded)";
            logLine("shader %s: %s", name, error.c_str());
            return nullptr;
        }
        ID3DBlob* code = nullptr;
        ID3DBlob* errors = nullptr;
        HRESULT hr = compileFn(source, strlen(source), name, nullptr, nullptr, "main", profile, 0, 0, &code, &errors);
        if (errors && errors->GetBufferPointer() && errors->GetBufferSize() > 0) {
            std::string msg(static_cast<const char*>(errors->GetBufferPointer()), errors->GetBufferSize());
            while (!msg.empty() && (msg.back() == '\0' || msg.back() == '\n' || msg.back() == '\r')) msg.pop_back();
            if (FAILED(hr) || !code) {
                error = msg;
            } else if (!msg.empty()) {
                logLine("shader %s (%s) warnings: %s", name, profile, msg.c_str());
            }
        }
        safeRelease(errors);
        if (FAILED(hr) || !code) {
            safeRelease(code);
            if (error.empty()) error = fmt("D3DCompile failed hr=0x%08lx", static_cast<unsigned long>(hr));
            logLine("shader %s (%s) FAILED: %s", name, profile, error.c_str());
            return nullptr;
        }
        return code;
    }
};

// ============================================================== stage results

struct StageResult {
    std::string id;
    std::string title;
    bool ran = false;
    bool ok = false;
    std::string error;
    int drawsPerFrame = 0;
    std::vector<float> frameMs;
    std::vector<float> submitMs;
    double seconds = 0.0;
    double avgFps = 0, avgMs = 0, medianMs = 0, p95Ms = 0, low1Fps = 0, submitAvgMs = 0, kdrawsPerSec = 0;
    double usPerDraw = 0;
    std::string bottleneck = "n/a";
    std::vector<std::pair<std::string, double>> extra;

    double extraValue(const char* key) const {
        for (const auto& kv : extra)
            if (kv.first == key) return kv.second;
        return 0.0;
    }

    void finalize() {
        const size_t n = frameMs.size();
        if (n == 0) return;
        std::vector<float> sorted(frameMs);
        std::sort(sorted.begin(), sorted.end());
        double sum = 0, sumSubmit = 0;
        for (float v : frameMs) sum += v;
        for (float v : submitMs) sumSubmit += v;
        seconds = sum / 1000.0;
        avgMs = sum / double(n);
        avgFps = avgMs > 0 ? 1000.0 / avgMs : 0;
        medianMs = (n % 2) ? sorted[n / 2] : 0.5 * (sorted[n / 2 - 1] + sorted[n / 2]);
        size_t p95 = size_t(std::ceil(0.95 * double(n)));
        p95Ms = sorted[std::min(n - 1, p95 > 0 ? p95 - 1 : 0)];
        size_t worst = std::max<size_t>(1, n / 100);
        double worstSum = 0;
        for (size_t i = n - worst; i < n; ++i) worstSum += sorted[i];
        low1Fps = worstSum > 0 ? 1000.0 / (worstSum / double(worst)) : 0;
        submitAvgMs = submitMs.empty() ? 0 : sumSubmit / double(submitMs.size());
        kdrawsPerSec = double(drawsPerFrame) * avgFps / 1000.0;
        usPerDraw = drawsPerFrame > 0 ? submitAvgMs * 1000.0 / double(drawsPerFrame) : 0;
        double ratio = avgMs > 0 ? submitAvgMs / avgMs : 0;
        bottleneck = ratio >= 0.80 ? "cpu" : (ratio <= 0.50 ? "gpu" : "balanced");
    }
};

// ============================================================== math helpers

struct Vec3 {
    float x, y, z;
};
Vec3 sub(Vec3 a, Vec3 b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
float dot3(Vec3 a, Vec3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
Vec3 cross3(Vec3 a, Vec3 b) { return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}; }
Vec3 norm3(Vec3 a) {
    float l = std::sqrt(dot3(a, a));
    return l > 0 ? Vec3{a.x / l, a.y / l, a.z / l} : a;
}

// Row-major 4x4, column vectors: clip = M * v.
struct Mat4 {
    float m[16];
};
Mat4 mul(const Mat4& a, const Mat4& b) {
    Mat4 r;
    for (int i = 0; i < 4; ++i)
        for (int j = 0; j < 4; ++j)
            r.m[i * 4 + j] = a.m[i * 4 + 0] * b.m[0 * 4 + j] + a.m[i * 4 + 1] * b.m[1 * 4 + j] +
                             a.m[i * 4 + 2] * b.m[2 * 4 + j] + a.m[i * 4 + 3] * b.m[3 * 4 + j];
    return r;
}
Mat4 lookAtLH(Vec3 eye, Vec3 at, Vec3 up) {
    Vec3 z = norm3(sub(at, eye));
    Vec3 x = norm3(cross3(up, z));
    Vec3 y = cross3(z, x);
    return Mat4{{x.x, x.y, x.z, -dot3(x, eye), y.x, y.y, y.z, -dot3(y, eye), z.x, z.y, z.z, -dot3(z, eye), 0, 0, 0, 1}};
}
Mat4 perspectiveLH(float fovY, float aspect, float zn, float zf) {
    float f = 1.0f / std::tan(fovY * 0.5f);
    float q = zf / (zf - zn);
    return Mat4{{f / aspect, 0, 0, 0, 0, f, 0, 0, 0, 0, q, -zn * q, 0, 0, 1, 0}};
}

// ============================================================== renderer

struct HudVertex {
    float x, y, u, v;
    float r, g, b, a;
};

struct Color {
    float r, g, b, a;
};

struct GridVertex {
    float x, y, u, v;
};

struct CubeVertex {
    float px, py, pz, nx, ny, nz;
};

struct SceneObject {
    float x, z, size, height, rot, phase;
    float r, g, b;
    bool moving;
};

class Renderer {
public:
    HWND hwnd = nullptr;
    ID3D11Device* device = nullptr;
    ID3D11DeviceContext* ctx = nullptr;
    IDXGISwapChain* swap = nullptr;
    ID3D11RenderTargetView* rtv = nullptr;
    ID3D11Texture2D* depthTex = nullptr;
    ID3D11DepthStencilView* dsv = nullptr;
    DXGI_FORMAT depthFormat = DXGI_FORMAT_D24_UNORM_S8_UINT;
    int width = 0, height = 0;
    D3D_FEATURE_LEVEL featureLevel = D3D_FEATURE_LEVEL_10_0;
    std::string adapterName = "unknown";
    std::string swapEffect = "flip_discard";
    bool deviceLost = false;

    ShaderCompiler compiler;

    // shared state objects
    ID3D11SamplerState* sampPoint = nullptr;
    ID3D11SamplerState* sampLinear = nullptr;
    ID3D11BlendState* blendAlpha = nullptr;
    ID3D11BlendState* blendOpaque = nullptr;
    ID3D11RasterizerState* rsNoCull = nullptr;
    ID3D11RasterizerState* rsNoCullCCW = nullptr;
    ID3D11DepthStencilState* dsOff = nullptr;
    ID3D11DepthStencilState* dsOn = nullptr;

    // HUD
    ID3D11VertexShader* hudVS = nullptr;
    ID3D11PixelShader* hudPS = nullptr;
    ID3D11InputLayout* hudIL = nullptr;
    ID3D11Buffer* hudVB = nullptr;
    ID3D11Texture2D* fontTex = nullptr;
    ID3D11ShaderResourceView* fontSRV = nullptr;
    std::string hudError;
    std::vector<HudVertex> hud;

    // procedural textures
    ID3D11Texture2D* tex[4] = {};
    ID3D11ShaderResourceView* srv[4] = {};

    // full-screen triangle
    ID3D11Buffer* fsVB = nullptr;
    ID3D11VertexShader* fsVS = nullptr;
    ID3D11InputLayout* fsIL = nullptr;
    std::string fsError;

    bool init(HWND window, int w, int h) {
        hwnd = window;
        width = std::max(64, w);
        height = std::max(64, h);
        const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_10_0};
        HRESULT hr = E_FAIL;
        for (int attempt = 0; attempt < 2 && FAILED(hr); ++attempt) {
            DXGI_SWAP_CHAIN_DESC sd{};
            sd.BufferCount = attempt == 0 ? 2 : 1;
            sd.BufferDesc.Width = UINT(width);
            sd.BufferDesc.Height = UINT(height);
            sd.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
            sd.BufferDesc.RefreshRate.Numerator = 0;
            sd.BufferDesc.RefreshRate.Denominator = 1;
            sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
            sd.OutputWindow = hwnd;
            sd.SampleDesc.Count = 1;
            sd.Windowed = TRUE;
            sd.SwapEffect = attempt == 0 ? DXGI_SWAP_EFFECT_FLIP_DISCARD : DXGI_SWAP_EFFECT_DISCARD;
            hr = D3D11CreateDeviceAndSwapChain(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0, levels, 3,
                                               D3D11_SDK_VERSION, &sd, &swap, &device, &featureLevel, &ctx);
            if (FAILED(hr)) {
                logLine("D3D11CreateDeviceAndSwapChain(%s) failed hr=0x%08lx", attempt == 0 ? "flip_discard" : "discard",
                        static_cast<unsigned long>(hr));
                safeRelease(swap);
                safeRelease(ctx);
                safeRelease(device);
            } else {
                swapEffect = attempt == 0 ? "flip_discard" : "discard";
            }
        }
        if (FAILED(hr)) return false;
        queryAdapter();
        if (!createTargets()) return false;
        createStates();
        if (!compiler.load()) logLine("d3dcompiler_47.dll not found: every stage will report a shader error");
        else logLine("shader compiler: %s", compiler.dllName.c_str());
        createHud();
        createTextures();
        createFullscreen();
        return true;
    }

    void queryAdapter() {
        IDXGIDevice* dxgiDev = nullptr;
        if (SUCCEEDED(device->QueryInterface(__uuidof(IDXGIDevice), reinterpret_cast<void**>(&dxgiDev))) && dxgiDev) {
            IDXGIAdapter* adapter = nullptr;
            if (SUCCEEDED(dxgiDev->GetAdapter(&adapter)) && adapter) {
                DXGI_ADAPTER_DESC desc{};
                if (SUCCEEDED(adapter->GetDesc(&desc))) {
                    char name[256] = {};
                    WideCharToMultiByte(CP_UTF8, 0, desc.Description, -1, name, sizeof(name) - 1, nullptr, nullptr);
                    adapterName = name[0] ? name : "unknown";
                }
                adapter->Release();
            }
            dxgiDev->Release();
        }
    }

    bool createTargets() {
        ID3D11Texture2D* back = nullptr;
        HRESULT hr = swap->GetBuffer(0, __uuidof(ID3D11Texture2D), reinterpret_cast<void**>(&back));
        if (FAILED(hr) || !back) {
            logLine("GetBuffer failed hr=0x%08lx", static_cast<unsigned long>(hr));
            return false;
        }
        hr = device->CreateRenderTargetView(back, nullptr, &rtv);
        back->Release();
        if (FAILED(hr)) {
            logLine("CreateRenderTargetView failed hr=0x%08lx", static_cast<unsigned long>(hr));
            return false;
        }
        const DXGI_FORMAT formats[] = {DXGI_FORMAT_D24_UNORM_S8_UINT, DXGI_FORMAT_D32_FLOAT};
        for (DXGI_FORMAT f : formats) {
            D3D11_TEXTURE2D_DESC dd{};
            dd.Width = UINT(width);
            dd.Height = UINT(height);
            dd.MipLevels = 1;
            dd.ArraySize = 1;
            dd.Format = f;
            dd.SampleDesc.Count = 1;
            dd.Usage = D3D11_USAGE_DEFAULT;
            dd.BindFlags = D3D11_BIND_DEPTH_STENCIL;
            if (SUCCEEDED(device->CreateTexture2D(&dd, nullptr, &depthTex)) &&
                SUCCEEDED(device->CreateDepthStencilView(depthTex, nullptr, &dsv))) {
                depthFormat = f;
                break;
            }
            safeRelease(dsv);
            safeRelease(depthTex);
        }
        if (!dsv) logLine("depth buffer unavailable: stage 6 runs without depth");
        return true;
    }

    void releaseTargets() {
        if (ctx) ctx->OMSetRenderTargets(0, nullptr, nullptr);
        safeRelease(rtv);
        safeRelease(dsv);
        safeRelease(depthTex);
    }

    void handleResize() {
        int w = g_pendingW, h = g_pendingH;
        if (w <= 0 || h <= 0 || (w == width && h == height)) return;
        releaseTargets();
        if (ctx) ctx->Flush();
        HRESULT hr = swap->ResizeBuffers(0, UINT(w), UINT(h), DXGI_FORMAT_UNKNOWN, 0);
        if (FAILED(hr)) logLine("ResizeBuffers(%d x %d) failed hr=0x%08lx", w, h, static_cast<unsigned long>(hr));
        else {
            width = w;
            height = h;
        }
        if (!createTargets()) deviceLost = true;
        logLine("resized to %d x %d", width, height);
    }

    void createStates() {
        D3D11_SAMPLER_DESC s{};
        s.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
        s.AddressU = s.AddressV = s.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        s.MaxLOD = D3D11_FLOAT32_MAX;
        s.ComparisonFunc = D3D11_COMPARISON_NEVER;
        device->CreateSamplerState(&s, &sampPoint);
        s.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        s.AddressU = s.AddressV = s.AddressW = D3D11_TEXTURE_ADDRESS_WRAP;
        device->CreateSamplerState(&s, &sampLinear);

        D3D11_BLEND_DESC b{};
        b.RenderTarget[0].BlendEnable = TRUE;
        b.RenderTarget[0].SrcBlend = D3D11_BLEND_SRC_ALPHA;
        b.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
        b.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
        b.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
        b.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
        b.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
        b.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
        device->CreateBlendState(&b, &blendAlpha);
        b.RenderTarget[0].BlendEnable = FALSE;
        device->CreateBlendState(&b, &blendOpaque);

        D3D11_RASTERIZER_DESC r{};
        r.FillMode = D3D11_FILL_SOLID;
        r.CullMode = D3D11_CULL_NONE;
        r.DepthClipEnable = TRUE;
        device->CreateRasterizerState(&r, &rsNoCull);
        r.FrontCounterClockwise = TRUE;
        device->CreateRasterizerState(&r, &rsNoCullCCW);

        D3D11_DEPTH_STENCIL_DESC d{};
        d.DepthEnable = FALSE;
        d.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ZERO;
        d.DepthFunc = D3D11_COMPARISON_ALWAYS;
        device->CreateDepthStencilState(&d, &dsOff);
        d.DepthEnable = TRUE;
        d.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
        d.DepthFunc = D3D11_COMPARISON_LESS;
        device->CreateDepthStencilState(&d, &dsOn);
    }

    ID3D11Buffer* makeBuffer(UINT bytes, UINT bind, const void* init, bool dynamic) {
        D3D11_BUFFER_DESC bd{};
        bd.ByteWidth = bytes;
        bd.BindFlags = bind;
        bd.Usage = dynamic ? D3D11_USAGE_DYNAMIC : D3D11_USAGE_IMMUTABLE;
        bd.CPUAccessFlags = dynamic ? D3D11_CPU_ACCESS_WRITE : 0;
        D3D11_SUBRESOURCE_DATA sd{};
        sd.pSysMem = init;
        ID3D11Buffer* buf = nullptr;
        HRESULT hr = device->CreateBuffer(&bd, init ? &sd : nullptr, &buf);
        if (FAILED(hr)) logLine("CreateBuffer(%u bytes) failed hr=0x%08lx", bytes, static_cast<unsigned long>(hr));
        return buf;
    }

    ID3D11VertexShader* makeVS(const char* src, const char* name, const D3D11_INPUT_ELEMENT_DESC* layout, UINT count,
                               ID3D11InputLayout** il, std::string& error) {
        ID3DBlob* blob = compiler.compile(src, name, "vs_4_0", error);
        if (!blob) return nullptr;
        ID3D11VertexShader* vs = nullptr;
        HRESULT hr = device->CreateVertexShader(blob->GetBufferPointer(), blob->GetBufferSize(), nullptr, &vs);
        if (SUCCEEDED(hr) && il) hr = device->CreateInputLayout(layout, count, blob->GetBufferPointer(), blob->GetBufferSize(), il);
        blob->Release();
        if (FAILED(hr)) {
            error = fmt("CreateVertexShader/InputLayout(%s) failed hr=0x%08lx", name, static_cast<unsigned long>(hr));
            logLine("%s", error.c_str());
            safeRelease(vs);
            if (il) safeRelease(*il);
            return nullptr;
        }
        return vs;
    }

    ID3D11PixelShader* makePS(const char* src, const char* name, std::string& error) {
        ID3DBlob* blob = compiler.compile(src, name, "ps_4_0", error);
        if (!blob) return nullptr;
        ID3D11PixelShader* ps = nullptr;
        HRESULT hr = device->CreatePixelShader(blob->GetBufferPointer(), blob->GetBufferSize(), nullptr, &ps);
        blob->Release();
        if (FAILED(hr)) {
            error = fmt("CreatePixelShader(%s) failed hr=0x%08lx", name, static_cast<unsigned long>(hr));
            logLine("%s", error.c_str());
            return nullptr;
        }
        return ps;
    }

    void createHud() {
        std::vector<uint32_t> atlas(size_t(mdeck_font::kAtlasW) * mdeck_font::kAtlasH, 0x00FFFFFFu);
        for (int code = 0; code < 128; ++code) {
            int cx = (code % 16) * 8, cy = (code / 16) * 8;
            for (int y = 0; y < 8; ++y)
                for (int x = 0; x < 8; ++x)
                    if (mdeck_font::pixel(code, x, y)) atlas[size_t(cy + y) * mdeck_font::kAtlasW + size_t(cx + x)] = 0xFFFFFFFFu;
        }
        D3D11_TEXTURE2D_DESC td{};
        td.Width = mdeck_font::kAtlasW;
        td.Height = mdeck_font::kAtlasH;
        td.MipLevels = 1;
        td.ArraySize = 1;
        td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        td.SampleDesc.Count = 1;
        td.Usage = D3D11_USAGE_IMMUTABLE;
        td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        D3D11_SUBRESOURCE_DATA sd{};
        sd.pSysMem = atlas.data();
        sd.SysMemPitch = mdeck_font::kAtlasW * 4;
        if (SUCCEEDED(device->CreateTexture2D(&td, &sd, &fontTex))) device->CreateShaderResourceView(fontTex, nullptr, &fontSRV);

        const D3D11_INPUT_ELEMENT_DESC layout[] = {
            {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0},
            {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 8, D3D11_INPUT_PER_VERTEX_DATA, 0},
            {"COLOR", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 16, D3D11_INPUT_PER_VERTEX_DATA, 0},
        };
        std::string err;
        hudVS = makeVS(mdeck_shaders::kHudVS, "hud_vs", layout, 3, &hudIL, err);
        if (!hudVS) hudError = err;
        hudPS = makePS(mdeck_shaders::kHudPS, "hud_ps", err);
        if (!hudPS) hudError = err;
        hudVB = makeBuffer(UINT(sizeof(HudVertex) * kHudMaxVerts), D3D11_BIND_VERTEX_BUFFER, nullptr, true);
        hud.reserve(kHudMaxVerts);
    }

    void createTextures() {
        const int n = kBandwidthTexSize;
        std::vector<uint32_t> px(size_t(n) * n);
        for (int t = 0; t < 4; ++t) {
            Rng rng(0x1234u + uint64_t(t) * 7919u);
            for (int y = 0; y < n; ++y) {
                for (int x = 0; x < n; ++x) {
                    float fx = float(x) / float(n), fy = float(y) / float(n);
                    float r = 0, g = 0, b = 0;
                    if (t == 0) {  // checker + gradient
                        bool c = ((x / 32) + (y / 32)) & 1;
                        r = c ? 0.9f : 0.2f;
                        g = 0.3f + 0.6f * fx;
                        b = 0.3f + 0.6f * fy;
                    } else if (t == 1) {  // rings
                        float dx = fx - 0.5f, dy = fy - 0.5f;
                        float d = std::sqrt(dx * dx + dy * dy);
                        float v = 0.5f + 0.5f * std::sin(d * 80.0f);
                        r = v;
                        g = 0.4f * v + 0.2f;
                        b = 1.0f - v;
                    } else if (t == 2) {  // noise
                        float v = rng.uniform();
                        r = v;
                        g = rng.uniform();
                        b = 0.5f * (v + rng.uniform());
                    } else {  // stripes
                        float v = 0.5f + 0.5f * std::sin((fx + fy) * 120.0f);
                        r = 0.2f + 0.7f * v;
                        g = 0.8f * (1.0f - v);
                        b = 0.5f;
                    }
                    auto q = [](float f) { return uint32_t(std::min(255.0f, std::max(0.0f, f * 255.0f))); };
                    px[size_t(y) * n + x] = q(r) | (q(g) << 8) | (q(b) << 16) | 0xFF000000u;
                }
            }
            D3D11_TEXTURE2D_DESC td{};
            td.Width = UINT(n);
            td.Height = UINT(n);
            td.MipLevels = 1;
            td.ArraySize = 1;
            td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
            td.SampleDesc.Count = 1;
            td.Usage = D3D11_USAGE_IMMUTABLE;
            td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
            D3D11_SUBRESOURCE_DATA sd{};
            sd.pSysMem = px.data();
            sd.SysMemPitch = UINT(n * 4);
            if (SUCCEEDED(device->CreateTexture2D(&td, &sd, &tex[t]))) device->CreateShaderResourceView(tex[t], nullptr, &srv[t]);
        }
    }

    void createFullscreen() {
        const float tri[6] = {-1.0f, -1.0f, -1.0f, 3.0f, 3.0f, -1.0f};
        fsVB = makeBuffer(sizeof(tri), D3D11_BIND_VERTEX_BUFFER, tri, false);
        const D3D11_INPUT_ELEMENT_DESC layout[] = {
            {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0},
        };
        fsVS = makeVS(mdeck_shaders::kFullscreenVS, "fullscreen_vs", layout, 1, &fsIL, fsError);
    }

    void bindFullscreen() {
        UINT stride = sizeof(float) * 2, offset = 0;
        ctx->IASetInputLayout(fsIL);
        ctx->IASetVertexBuffers(0, 1, &fsVB, &stride, &offset);
        ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        ctx->VSSetShader(fsVS, nullptr, 0);
    }

    void beginFrame(Color clear, bool depth) {
        handleResize();
        if (!rtv) return;
        ctx->OMSetRenderTargets(1, &rtv, depth ? dsv : nullptr);
        D3D11_VIEWPORT vp{};
        vp.Width = float(width);
        vp.Height = float(height);
        vp.MaxDepth = 1.0f;
        ctx->RSSetViewports(1, &vp);
        const float c[4] = {clear.r, clear.g, clear.b, clear.a};
        ctx->ClearRenderTargetView(rtv, c);
        if (depth && dsv) ctx->ClearDepthStencilView(dsv, D3D11_CLEAR_DEPTH | D3D11_CLEAR_STENCIL, 1.0f, 0);
    }

    void present() {
        HRESULT hr = swap->Present(0, 0);
        if (hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET) {
            HRESULT reason = device->GetDeviceRemovedReason();
            logLine("Present: device lost hr=0x%08lx reason=0x%08lx", static_cast<unsigned long>(hr),
                    static_cast<unsigned long>(reason));
            deviceLost = true;
        }
    }

    // ---------------------------------------------------------- HUD batching (pixel coordinates)
    float scale() const { return float(std::max(1, int(std::lround(double(height) / 360.0)))); }

    void quad(float x0, float y0, float x1, float y1, float u0, float v0, float u1, float v1, Color c) {
        if (hud.size() + 6 > size_t(kHudMaxVerts)) return;
        float sx = 2.0f / float(width), sy = 2.0f / float(height);
        float ax = x0 * sx - 1.0f, bx = x1 * sx - 1.0f;
        float ay = 1.0f - y0 * sy, by = 1.0f - y1 * sy;
        HudVertex a{ax, ay, u0, v0, c.r, c.g, c.b, c.a};
        HudVertex b{bx, ay, u1, v0, c.r, c.g, c.b, c.a};
        HudVertex d{ax, by, u0, v1, c.r, c.g, c.b, c.a};
        HudVertex e{bx, by, u1, v1, c.r, c.g, c.b, c.a};
        hud.push_back(a);
        hud.push_back(b);
        hud.push_back(d);
        hud.push_back(d);
        hud.push_back(b);
        hud.push_back(e);
    }

    void rect(float x, float y, float w, float h, Color c) {
        const float cu = (float((mdeck_font::kSolidCell % 16) * 8) + 4.0f) / float(mdeck_font::kAtlasW);
        const float cv = (float((mdeck_font::kSolidCell / 16) * 8) + 4.0f) / float(mdeck_font::kAtlasH);
        quad(x, y, x + w, y + h, cu, cv, cu, cv, c);
    }

    float text(float x, float y, float s, const std::string& str, Color c) {
        const float gw = 8.0f * s;
        float cx = x;
        for (unsigned char ch : str) {
            int code = (ch >= 32 && ch < 127) ? int(ch) : '?';
            if (code != ' ') {
                float u0 = float((code % 16) * 8) / float(mdeck_font::kAtlasW);
                float v0 = float((code / 16) * 8) / float(mdeck_font::kAtlasH);
                quad(cx, y, cx + gw, y + gw, u0, v0, u0 + 8.0f / float(mdeck_font::kAtlasW), v0 + 8.0f / float(mdeck_font::kAtlasH), c);
            }
            cx += gw;
        }
        return cx;
    }

    float textWidth(float s, const std::string& str) const { return 8.0f * s * float(str.size()); }

    void flushHud() {
        if (hud.empty()) return;
        if (!hudVS || !hudPS || !hudIL || !hudVB || !fontSRV || !rtv) {
            hud.clear();
            return;
        }
        D3D11_MAPPED_SUBRESOURCE map{};
        if (FAILED(ctx->Map(hudVB, 0, D3D11_MAP_WRITE_DISCARD, 0, &map))) {
            hud.clear();
            return;
        }
        memcpy(map.pData, hud.data(), hud.size() * sizeof(HudVertex));
        ctx->Unmap(hudVB, 0);
        UINT stride = sizeof(HudVertex), offset = 0;
        ctx->OMSetRenderTargets(1, &rtv, nullptr);
        ctx->IASetInputLayout(hudIL);
        ctx->IASetVertexBuffers(0, 1, &hudVB, &stride, &offset);
        ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        ctx->VSSetShader(hudVS, nullptr, 0);
        ctx->PSSetShader(hudPS, nullptr, 0);
        ctx->PSSetShaderResources(0, 1, &fontSRV);
        ctx->PSSetSamplers(0, 1, &sampPoint);
        const float bf[4] = {0, 0, 0, 0};
        ctx->OMSetBlendState(blendAlpha, bf, 0xFFFFFFFFu);
        ctx->OMSetDepthStencilState(dsOff, 0);
        ctx->RSSetState(rsNoCull);
        ctx->Draw(UINT(hud.size()), 0);
        hud.clear();
    }

    void shutdown() {
        if (ctx) {
            ctx->ClearState();
            ctx->Flush();
        }
        for (int i = 0; i < 4; ++i) {
            safeRelease(srv[i]);
            safeRelease(tex[i]);
        }
        safeRelease(fsVB);
        safeRelease(fsVS);
        safeRelease(fsIL);
        safeRelease(hudVS);
        safeRelease(hudPS);
        safeRelease(hudIL);
        safeRelease(hudVB);
        safeRelease(fontSRV);
        safeRelease(fontTex);
        safeRelease(sampPoint);
        safeRelease(sampLinear);
        safeRelease(blendAlpha);
        safeRelease(blendOpaque);
        safeRelease(rsNoCull);
        safeRelease(rsNoCullCCW);
        safeRelease(dsOff);
        safeRelease(dsOn);
        releaseTargets();
        if (swap) swap->SetFullscreenState(FALSE, nullptr);
        safeRelease(swap);
        safeRelease(ctx);
        safeRelease(device);
        if (compiler.module) FreeLibrary(compiler.module);
        compiler.module = nullptr;
    }
};

Renderer g_r;
std::vector<StageResult> g_stages;
int g_stageIndex = 0;
float g_spark[240] = {};
int g_sparkPos = 0;
int g_sparkCount = 0;

const Color kWhite{1, 1, 1, 1};
const Color kDim{0.70f, 0.74f, 0.80f, 1};
const Color kAccent{0.30f, 0.80f, 1.00f, 1};
const Color kGood{0.40f, 0.90f, 0.50f, 1};
const Color kWarn{1.00f, 0.75f, 0.30f, 1};
const Color kBad{1.00f, 0.40f, 0.40f, 1};
const Color kPanel{0.02f, 0.03f, 0.06f, 0.72f};

void sparkReset() {
    g_sparkPos = 0;
    g_sparkCount = 0;
}

void sparkPush(float ms) {
    g_spark[g_sparkPos] = ms;
    g_sparkPos = (g_sparkPos + 1) % 240;
    g_sparkCount = std::min(240, g_sparkCount + 1);
}

// Top information bar + bottom frame-time sparkline.
void drawLiveHud(const StageResult& st, double progress, double fps, double frameMs, double submitMs, const std::string& line2) {
    Renderer& r = g_r;
    const float sTitle = r.width >= 1100 ? 2.0f : 1.0f;
    const float sBody = r.width >= 1600 ? 2.0f : 1.0f;
    const float pad = 6.0f * sTitle;
    const float row1H = 8.0f * sTitle;
    const float row2H = 8.0f * sBody;
    const float barH = pad + row1H + 4.0f * sTitle + row2H + pad + 4.0f * sBody;
    r.rect(0, 0, float(r.width), barH, kPanel);
    std::string title = fmt("[%d/6] %s", g_stageIndex + 1, st.title.c_str());
    r.text(pad, pad, sTitle, title, kWhite);
    std::string live = fps > 0 ? fmt("%.1f FPS | %.2f ms", fps, frameMs) : std::string("running...");
    float lw = r.textWidth(sTitle, live);
    r.text(float(r.width) - lw - pad, pad, sTitle, live, kAccent);
    std::string subLine = fps > 0 ? fmt("MDeckBench %s | submit %.2f ms | %s", kVersion, submitMs, line2.c_str())
                                  : fmt("MDeckBench %s | %s", kVersion, line2.c_str());
    const size_t maxSub = size_t(std::max(16.0f, (float(r.width) - pad * 2.0f) / (8.0f * sBody)));
    if (subLine.size() > maxSub) subLine.resize(maxSub);
    r.text(pad, pad + row1H + 4.0f * sTitle, sBody, subLine, kDim);
    // progress bar (overall stage progress)
    float py = barH - 4.0f * sBody;
    r.rect(pad, py, float(r.width) - pad * 2, sBody * 2.0f, Color{1, 1, 1, 0.15f});
    float p = float(std::min(1.0, std::max(0.0, progress)));
    r.rect(pad, py, (float(r.width) - pad * 2) * p, sBody * 2.0f, kAccent);

    // sparkline of the last 240 frame times
    if (g_sparkCount > 1) {
        const float s = r.scale();
        const float h = 30.0f * s;
        const float y0 = float(r.height) - h - pad;
        const float w = std::min(float(r.width) - pad * 2, 240.0f * 2.0f * s);
        r.rect(pad - 2, y0 - 8.0f * sBody - 4, w + 4, h + 8.0f * sBody + 6, kPanel);
        float maxMs = 16.7f;
        for (int i = 0; i < g_sparkCount; ++i) maxMs = std::max(maxMs, g_spark[i]);
        maxMs = std::min(maxMs, 250.0f);
        r.text(pad, y0 - 8.0f * sBody - 2, sBody, fmt("frame ms (max %.1f)", maxMs), kDim);
        const float step = w / 240.0f;
        // 16.7 ms and 33.3 ms guides
        float g60 = y0 + h - h * (16.7f / maxMs);
        float g30 = y0 + h - h * (33.3f / maxMs);
        r.rect(pad, g60, w, 1, Color{0.4f, 0.9f, 0.5f, 0.35f});
        if (33.3f < maxMs) r.rect(pad, g30, w, 1, Color{1.0f, 0.75f, 0.3f, 0.35f});
        for (int i = 0; i < g_sparkCount; ++i) {
            int idx = (g_sparkPos - g_sparkCount + i + 480) % 240;
            float v = std::min(g_spark[idx], maxMs);
            float bh = std::max(1.0f, h * (v / maxMs));
            Color c = v <= 17.5f ? kGood : (v <= 34.0f ? kWarn : kBad);
            r.rect(pad + step * float(240 - g_sparkCount + i), y0 + h - bh, std::max(1.0f, step * 0.8f), bh, c);
        }
    }
}

// ============================================================== stage 1: CPU / FEX

volatile uint64_t g_sink = 0;

struct CpuContext {
    StageResult* st = nullptr;
    double start = 0;
    double total = 1;
    double lastFrame = 0;
    std::string sub;
    double lastMetric = 0;
    const char* metricName = "";
};

// Presents one HUD frame at most every 100 ms so the CPU stage never looks
// like a stalled game, and lets ESC / close interrupt the stage.
bool cpuTick(CpuContext& c, bool force = false) {
    double t = nowSec();
    if (!force && t - c.lastFrame < 0.1) return !g_quit;
    pumpMessages();
    double prog = (t - c.start) / c.total;
    double frame = c.lastFrame > 0 ? (t - c.lastFrame) * 1000.0 : 0;
    c.lastFrame = t;
    g_r.beginFrame(Color{0.05f, 0.06f, 0.09f, 1}, false);
    // animated activity bar so the screen visibly moves
    float s = g_r.scale();
    float w = float(g_r.width), h = float(g_r.height);
    float phase = float(std::fmod(t, 2.0) / 2.0);
    g_r.rect(w * 0.1f, h * 0.45f, w * 0.8f, 6 * s, Color{1, 1, 1, 0.08f});
    g_r.rect(w * 0.1f + w * 0.7f * phase, h * 0.45f, w * 0.1f, 6 * s, kAccent);
    std::string metric = c.lastMetric > 0 ? fmt("%s: %.3f", c.metricName, c.lastMetric) : std::string("measuring...");
    g_r.text(w * 0.1f, h * 0.45f - 14 * s, s, c.sub, kWhite);
    g_r.text(w * 0.1f, h * 0.45f + 12 * s, s, metric, kAccent);
    if (frame > 0) sparkPush(float(frame));
    drawLiveHud(*c.st, prog, 0, frame, 0, "FEX x86-64 JIT: pure CPU work, HUD refreshed every 100 ms");
    g_r.flushHud();
    g_r.present();
    return !g_quit && !g_r.deviceLost;
}

// ① a: L1-resident read-modify-write hash walk. Every iteration is a dependent
// load + store, which is exactly where FEX's TSO emulation inserts ordering.
double cpuRmwNsPerOp(CpuContext& c, double budget) {
    std::vector<uint32_t> table(16384, 1u);
    const uint32_t mask = 16383;
    uint64_t ops = 0;
    uint32_t h = 2166136261u, acc = 0;
    double t0 = nowSec(), workSec = 0;
    while (nowSec() - t0 < budget) {
        const int chunk = 1 << 18;
        double ct0 = nowSec();
        for (int i = 0; i < chunk; ++i) {
            h = (h ^ uint32_t(i)) * 16777619u;
            uint32_t idx = h & mask;
            uint32_t v = table[idx] + acc;
            table[idx] = v ^ (v >> 3);
            acc += v;
        }
        workSec += nowSec() - ct0;
        ops += chunk;
        c.lastMetric = workSec * 1e9 / double(ops);
        if (!cpuTick(c)) break;
    }
    g_sink += acc;
    return ops ? workSec * 1e9 / double(ops) : 0;
}

// ① b: DRAM pointer chase over a 16 MB single random cycle (Sattolo).
double cpuChaseNs(CpuContext& c, double budget) {
    const uint32_t n = 4u << 20;
    std::vector<uint32_t> next(n);
    for (uint32_t i = 0; i < n; ++i) next[i] = i;
    Rng rng(42);
    for (uint32_t i = n - 1; i > 0; --i) {
        uint32_t j = uint32_t(rng.next() % i);
        std::swap(next[i], next[j]);
        if ((i & 0xFFFFF) == 0 && !cpuTick(c)) return 0;
    }
    uint32_t p = 0;
    uint64_t steps = 0;
    double t0 = nowSec(), workSec = 0;
    while (nowSec() - t0 < budget) {
        const int chunk = 1 << 17;
        double ct0 = nowSec();
        for (int i = 0; i < chunk; ++i) p = next[p];
        workSec += nowSec() - ct0;
        steps += chunk;
        c.lastMetric = workSec * 1e9 / double(steps);
        if (!cpuTick(c)) break;
    }
    g_sink += p;
    return steps ? workSec * 1e9 / double(steps) : 0;
}

// ① c: streaming read + write (32 MB -> 32 MB), GB/s of bytes moved.
double cpuStreamGBs(CpuContext& c, double budget) {
    const size_t n = (32u << 20) / sizeof(uint64_t);
    std::vector<uint64_t> a(n, 3), b(n, 0);
    uint64_t bytes = 0;
    double t0 = nowSec(), workSec = 0;
    size_t pos = 0;
    while (nowSec() - t0 < budget) {
        const size_t chunk = 1u << 18;
        double ct0 = nowSec();
        for (size_t i = 0; i < chunk; ++i) {
            size_t k = (pos + i) % n;
            b[k] = a[k] + uint64_t(i);
        }
        workSec += nowSec() - ct0;
        pos = (pos + chunk) % n;
        bytes += chunk * sizeof(uint64_t) * 2;
        c.lastMetric = workSec > 0 ? double(bytes) / workSec / 1e9 : 0;
        if (!cpuTick(c)) break;
    }
    g_sink += b[pos % n];
    return workSec > 0 ? double(bytes) / workSec / 1e9 : 0;
}

struct PrepObject {
    float x, y, z, rot, scale;
};

// One "game frame" of object preparation: per object build a world matrix,
// multiply by view-projection, frustum-test the 8 bounding-box corners.
int prepBatch(const PrepObject* objs, int n, const Mat4& vp, float t, float* out) {
    int visible = 0;
    for (int i = 0; i < n; ++i) {
        const PrepObject& o = objs[i];
        float c = std::cos(o.rot + t), s = std::sin(o.rot + t), k = o.scale;
        Mat4 w{{c * k, 0, s * k, o.x, 0, k, 0, o.y, -s * k, 0, c * k, o.z, 0, 0, 0, 1}};
        Mat4 m = mul(vp, w);
        memcpy(out + size_t(i) * 16, m.m, sizeof(m.m));
        int outside[6] = {0, 0, 0, 0, 0, 0};
        for (int corner = 0; corner < 8; ++corner) {
            float px = (corner & 1) ? 1.0f : -1.0f, py = (corner & 2) ? 1.0f : -1.0f, pz = (corner & 4) ? 1.0f : -1.0f;
            float cx = m.m[0] * px + m.m[1] * py + m.m[2] * pz + m.m[3];
            float cy = m.m[4] * px + m.m[5] * py + m.m[6] * pz + m.m[7];
            float cz = m.m[8] * px + m.m[9] * py + m.m[10] * pz + m.m[11];
            float cw = m.m[12] * px + m.m[13] * py + m.m[14] * pz + m.m[15];
            outside[0] += cx < -cw;
            outside[1] += cx > cw;
            outside[2] += cy < -cw;
            outside[3] += cy > cw;
            outside[4] += cz < 0;
            outside[5] += cz > cw;
        }
        bool culled = false;
        for (int p = 0; p < 6; ++p) culled = culled || outside[p] == 8;
        visible += culled ? 0 : 1;
    }
    return visible;
}

std::vector<PrepObject> makePrepObjects(uint64_t seed) {
    std::vector<PrepObject> v(4000);
    Rng rng(seed);
    for (auto& o : v) {
        o.x = (rng.uniform() - 0.5f) * 200.0f;
        o.y = rng.uniform() * 10.0f;
        o.z = (rng.uniform() - 0.5f) * 200.0f;
        o.rot = rng.uniform() * 6.28f;
        o.scale = 0.5f + rng.uniform() * 2.0f;
    }
    return v;
}

Mat4 prepViewProj() {
    return mul(perspectiveLH(1.047f, 16.0f / 9.0f, 0.5f, 400.0f), lookAtLH({0, 30, -90}, {0, 0, 0}, {0, 1, 0}));
}

double cpuPrepMs(CpuContext& c, double budget) {
    std::vector<PrepObject> objs = makePrepObjects(7);
    std::vector<float> out(objs.size() * 16);
    Mat4 vp = prepViewProj();
    uint64_t batches = 0, vis = 0;
    double t0 = nowSec(), workSec = 0;
    while (nowSec() - t0 < budget) {
        double ct0 = nowSec();
        vis += uint64_t(prepBatch(objs.data(), int(objs.size()), vp, float(batches) * 0.01f, out.data()));
        workSec += nowSec() - ct0;
        ++batches;
        c.lastMetric = workSec * 1000.0 / double(batches);
        if (!cpuTick(c)) break;
    }
    g_sink += vis + uint64_t(out[5] * 10.0f);
    return batches ? workSec * 1000.0 / double(batches) : 0;
}

struct Worker {
    std::atomic<bool>* stop = nullptr;
    std::atomic<uint64_t> batches{0};
    uint64_t seed = 1;
};

DWORD WINAPI workerMain(LPVOID param) {
    Worker* w = static_cast<Worker*>(param);
    std::vector<PrepObject> objs = makePrepObjects(w->seed);
    std::vector<float> out(objs.size() * 16);
    Mat4 vp = prepViewProj();
    uint64_t local = 0, vis = 0;
    while (!w->stop->load(std::memory_order_relaxed)) {
        vis += uint64_t(prepBatch(objs.data(), int(objs.size()), vp, float(local) * 0.01f, out.data()));
        ++local;
        w->batches.store(local, std::memory_order_relaxed);
    }
    g_sink += vis;
    return 0;
}

// Throughput of `threads` workers in objects (millions) per second.
double cpuThreadsMops(CpuContext& c, int threads, double budget) {
    std::atomic<bool> stop{false};
    std::vector<Worker> workers(static_cast<size_t>(threads));
    std::vector<HANDLE> handles;
    for (int i = 0; i < threads; ++i) {
        workers[size_t(i)].stop = &stop;
        workers[size_t(i)].seed = 100 + uint64_t(i);
        HANDLE h = CreateThread(nullptr, 0, workerMain, &workers[size_t(i)], 0, nullptr);
        if (h) handles.push_back(h);
    }
    // let the workers build their data before timing
    Sleep(30);
    uint64_t startCount = 0;
    for (auto& w : workers) startCount += w.batches.load();
    double t0 = nowSec(), spent = 0;
    while (spent < budget) {
        Sleep(20);
        spent = nowSec() - t0;
        uint64_t now = 0;
        for (auto& w : workers) now += w.batches.load();
        c.lastMetric = spent > 0 ? double(now - startCount) * 4000.0 / spent / 1e6 : 0;
        if (!cpuTick(c)) break;
    }
    uint64_t endCount = 0;
    for (auto& w : workers) endCount += w.batches.load();
    spent = nowSec() - t0;
    stop = true;
    if (!handles.empty()) WaitForMultipleObjects(DWORD(handles.size()), handles.data(), TRUE, INFINITE);
    for (HANDLE h : handles) CloseHandle(h);
    if (int(handles.size()) != threads) return 0;
    return spent > 0 ? double(endCount - startCount) * 4000.0 / spent / 1e6 : 0;
}

void runCpuStage(StageResult& st) {
    st.ran = true;
    CpuContext c;
    c.st = &st;
    c.start = nowSec();
    const double k = g_opt.quick ? 0.33 : 1.0;
    c.total = 4.6 * k;
    SYSTEM_INFO si{};
    GetSystemInfo(&si);
    const int threads = std::max(1, std::min(4, int(si.dwNumberOfProcessors)));

    c.sub = "warm-up";
    c.metricName = "ns/op";
    cpuRmwNsPerOp(c, 0.6 * k * 0.5);
    c.sub = "1a  L1 read-modify-write hash walk (TSO barrier cost)";
    c.lastMetric = 0;
    double rmw = cpuRmwNsPerOp(c, 0.8 * k);
    c.sub = "1b  DRAM pointer chase, 16 MB random cycle";
    c.lastMetric = 0;
    double chase = (g_quit || g_r.deviceLost) ? 0 : cpuChaseNs(c, 0.7 * k);
    c.sub = "1c  streaming copy 32 MB";
    c.metricName = "GB/s";
    c.lastMetric = 0;
    double stream = (g_quit || g_r.deviceLost) ? 0 : cpuStreamGBs(c, 0.5 * k);
    c.sub = "2   4x4 matrix prep for 4,000 objects";
    c.metricName = "ms/4k";
    c.lastMetric = 0;
    double prep = (g_quit || g_r.deviceLost) ? 0 : cpuPrepMs(c, 0.8 * k);
    c.sub = "3   1 thread object prep throughput";
    c.metricName = "Mobj/s";
    c.lastMetric = 0;
    double st1 = (g_quit || g_r.deviceLost) ? 0 : cpuThreadsMops(c, 1, 0.6 * k);
    c.sub = fmt("3   %d threads object prep throughput", threads);
    c.lastMetric = 0;
    double stN = (g_quit || g_r.deviceLost) ? 0 : cpuThreadsMops(c, threads, 0.6 * k);

    st.extra = {{"rmw_ns", rmw},       {"chase_ns", chase}, {"stream_gbs", stream},
                {"prep_4k_ms", prep},  {"st_mobj_s", st1},  {"mt_mobj_s", stN},
                {"mt_threads", double(threads)}, {"mt_scaling", st1 > 0 ? stN / st1 : 0}};
    st.seconds = nowSec() - c.start;
    st.bottleneck = "cpu";
    st.ok = !g_quit && !g_r.deviceLost && prep > 0;
    if (g_quit) st.error = "interrupted";
    else if (g_r.deviceLost) st.error = "device lost";
    logLine("stage cpu_fex: rmw=%.3f ns chase=%.1f ns stream=%.2f GB/s prep_4k=%.3f ms st=%.2f Mobj/s mt=%.2f Mobj/s x%.2f (%d threads)",
            rmw, chase, stream, prep, st1, stN, st1 > 0 ? stN / st1 : 0, threads);
}

// ============================================================== render stage driver

template <typename DrawFn>
void runRenderStage(StageResult& st, bool depth, Color clear, const std::string& info, DrawFn draw) {
    st.ran = true;
    const double warm = g_opt.quick ? 0.3 : 0.6;
    const double meas = g_opt.quick ? 1.2 : 4.0;
    const double start = nowSec();
    double prevStart = -1, prevSubmit = 0;
    double liveFps = 0, liveMs = 0, liveSubmit = 0;
    st.frameMs.reserve(8192);
    st.submitMs.reserve(8192);
    sparkReset();
    while (pumpMessages() && !g_r.deviceLost) {
        const double t0 = nowSec();
        const double el = t0 - start;
        if (prevStart >= 0) {
            double fm = (t0 - prevStart) * 1000.0;
            sparkPush(float(fm));
            liveMs = liveMs > 0 ? liveMs * 0.9 + fm * 0.1 : fm;
            liveFps = liveMs > 0 ? 1000.0 / liveMs : 0;
            liveSubmit = liveSubmit > 0 ? liveSubmit * 0.9 + prevSubmit * 0.1 : prevSubmit;
            if (prevStart - start >= warm) {
                st.frameMs.push_back(float(fm));
                st.submitMs.push_back(float(prevSubmit));
            }
        }
        if (el >= warm + meas) break;
        g_r.beginFrame(clear, depth);
        draw(el);
        drawLiveHud(st, el / (warm + meas), liveFps, liveMs, liveSubmit,
                    el < warm ? std::string("warm-up  |  ") + info : info);
        g_r.flushHud();
        prevSubmit = (nowSec() - t0) * 1000.0;
        prevStart = t0;
        g_r.present();
    }
    st.finalize();
    st.ok = !st.frameMs.empty() && !g_quit && !g_r.deviceLost;
    if (g_quit && st.error.empty()) st.error = "interrupted";
    if (g_r.deviceLost && st.error.empty()) st.error = "device lost";
    logLine("stage %s: frames=%zu avg=%.1f fps (%.2f ms) median=%.2f ms p95=%.2f ms 1%%low=%.1f fps submit=%.2f ms draws=%d %.1f Kdraws/s bottleneck=%s",
            st.id.c_str(), st.frameMs.size(), st.avgFps, st.avgMs, st.medianMs, st.p95Ms, st.low1Fps, st.submitAvgMs,
            st.drawsPerFrame, st.kdrawsPerSec, st.bottleneck.c_str());
}

void failStage(StageResult& st, const std::string& error) {
    st.ran = true;
    st.ok = false;
    st.error = error.empty() ? "unknown error" : error;
    logLine("stage %s skipped: %s", st.id.c_str(), st.error.c_str());
    // show the error on screen for a moment so the user sees it
    const double t0 = nowSec();
    while (pumpMessages() && nowSec() - t0 < 1.2 && !g_r.deviceLost) {
        g_r.beginFrame(Color{0.15f, 0.04f, 0.04f, 1}, false);
        float s = g_r.scale();
        drawLiveHud(st, 1.0, 0, 0, 0, "stage skipped");
        std::string e = st.error.substr(0, size_t(std::max(10, int(float(g_r.width) / (8 * s)) - 4)));
        g_r.text(16 * s, float(g_r.height) * 0.45f, s, "SHADER / STAGE ERROR:", kBad);
        g_r.text(16 * s, float(g_r.height) * 0.45f + 12 * s, s, e, kWhite);
        g_r.flushHud();
        g_r.present();
        Sleep(16);
    }
}

// ============================================================== stages 2 + 3: draw calls

struct GridResources {
    ID3D11VertexShader* vs = nullptr;
    ID3D11InputLayout* il = nullptr;
    ID3D11PixelShader* psA = nullptr;
    ID3D11PixelShader* psB = nullptr;
    ID3D11Buffer* vb = nullptr;
    ID3D11Buffer* ib = nullptr;
    ID3D11Buffer* cb = nullptr;
    std::string error;

    bool create() {
        const D3D11_INPUT_ELEMENT_DESC layout[] = {
            {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0},
            {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 8, D3D11_INPUT_PER_VERTEX_DATA, 0},
        };
        vs = g_r.makeVS(mdeck_shaders::kGridVS, "grid_vs", layout, 2, &il, error);
        if (!vs) return false;
        psA = g_r.makePS(mdeck_shaders::kGridPSA, "grid_ps_a", error);
        if (!psA) return false;
        psB = g_r.makePS(mdeck_shaders::kGridPSB, "grid_ps_b", error);
        if (!psB) return false;
        std::vector<GridVertex> verts;
        verts.reserve(size_t(kGridCols) * kGridRows * 4);
        const float x0 = -0.98f, x1 = 0.98f, y0 = -0.72f, y1 = 0.74f;
        const float cw = (x1 - x0) / kGridCols, ch = (y1 - y0) / kGridRows;
        for (int r = 0; r < kGridRows; ++r) {
            for (int c = 0; c < kGridCols; ++c) {
                float ax = x0 + cw * (float(c) + 0.2f), bx = ax + cw * 0.6f;
                float ay = y0 + ch * (float(r) + 0.2f), by = ay + ch * 0.6f;
                float u = float(c) / kGridCols, v = float(r) / kGridRows;
                verts.push_back({ax, ay, u, v + 0.02f});
                verts.push_back({bx, ay, u + 0.02f, v + 0.02f});
                verts.push_back({ax, by, u, v});
                verts.push_back({bx, by, u + 0.02f, v});
            }
        }
        const uint16_t idx[6] = {0, 1, 2, 2, 1, 3};
        vb = g_r.makeBuffer(UINT(verts.size() * sizeof(GridVertex)), D3D11_BIND_VERTEX_BUFFER, verts.data(), false);
        ib = g_r.makeBuffer(sizeof(idx), D3D11_BIND_INDEX_BUFFER, idx, false);
        cb = g_r.makeBuffer(32, D3D11_BIND_CONSTANT_BUFFER, nullptr, true);
        if (!vb || !ib || !cb) {
            error = "grid buffer creation failed";
            return false;
        }
        return true;
    }

    void bind() {
        UINT stride = sizeof(GridVertex), offset = 0;
        auto* ctx = g_r.ctx;
        ctx->IASetInputLayout(il);
        ctx->IASetVertexBuffers(0, 1, &vb, &stride, &offset);
        ctx->IASetIndexBuffer(ib, DXGI_FORMAT_R16_UINT, 0);
        ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        ctx->VSSetShader(vs, nullptr, 0);
        ctx->VSSetConstantBuffers(0, 1, &cb);
        ctx->PSSetSamplers(0, 1, &g_r.sampLinear);
        ctx->OMSetDepthStencilState(g_r.dsOff, 0);
    }

    void writeCB(float ox, float oy, float scale, float uvShift, Color c) {
        D3D11_MAPPED_SUBRESOURCE m{};
        if (SUCCEEDED(g_r.ctx->Map(cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
            float* f = static_cast<float*>(m.pData);
            f[0] = ox;
            f[1] = oy;
            f[2] = scale;
            f[3] = uvShift;
            f[4] = c.r;
            f[5] = c.g;
            f[6] = c.b;
            f[7] = c.a;
            g_r.ctx->Unmap(cb, 0);
        }
    }

    void release() {
        safeRelease(vs);
        safeRelease(il);
        safeRelease(psA);
        safeRelease(psB);
        safeRelease(vb);
        safeRelease(ib);
        safeRelease(cb);
    }
};

void runSameStateStage(StageResult& st) {
    GridResources g;
    if (!g.create()) {
        failStage(st, g.error);
        g.release();
        return;
    }
    st.drawsPerFrame = kSameStateDraws;
    const float bf[4] = {0, 0, 0, 0};
    runRenderStage(st, false, Color{0.04f, 0.05f, 0.08f, 1}, "4,000 DrawIndexed/frame, same PSO + texture re-bound every draw",
                   [&](double t) {
                       auto* ctx = g_r.ctx;
                       g.bind();
                       g.writeCB(float(std::sin(t * 1.3)) * 0.01f, float(std::cos(t * 1.1)) * 0.01f, 1.0f, float(t * 0.05),
                                 Color{0.9f, 0.95f, 1.0f, 1});
                       for (int i = 0; i < kSameStateDraws; ++i) {
                           // redundant re-binds of identical state: what winemetal's dedup can skip
                           ctx->PSSetShader(g.psA, nullptr, 0);
                           ctx->PSSetShaderResources(0, 1, &g_r.srv[0]);
                           ctx->VSSetConstantBuffers(0, 1, &g.cb);
                           ctx->OMSetBlendState(g_r.blendOpaque, bf, 0xFFFFFFFFu);
                           ctx->RSSetState(g_r.rsNoCull);
                           ctx->DrawIndexed(6, 0, (i % (kGridCols * kGridRows)) * 4);
                       }
                   });
    g.release();
}

void runChurnStage(StageResult& st) {
    GridResources g;
    if (!g.create()) {
        failStage(st, g.error);
        g.release();
        return;
    }
    st.drawsPerFrame = kChurnDraws;
    const float bf[4] = {0, 0, 0, 0};
    runRenderStage(st, false, Color{0.06f, 0.04f, 0.08f, 1},
                   "3,000 DrawIndexed/frame: 2 PSO x 2 tex x blend/raster + Map(DISCARD) per draw", [&](double t) {
                       auto* ctx = g_r.ctx;
                       g.bind();
                       ID3D11PixelShader* ps[2] = {g.psA, g.psB};
                       ID3D11ShaderResourceView* tx[2] = {g_r.srv[1], g_r.srv[3]};
                       ID3D11BlendState* bl[2] = {g_r.blendOpaque, g_r.blendAlpha};
                       ID3D11RasterizerState* rs[2] = {g_r.rsNoCull, g_r.rsNoCullCCW};
                       for (int i = 0; i < kChurnDraws; ++i) {
                           float ph = float(t) * 2.0f + float(i) * 0.37f;
                           g.writeCB(std::sin(ph) * 0.004f, std::cos(ph) * 0.004f, 1.0f, float(i & 7) * 0.1f,
                                     Color{0.5f + 0.5f * std::sin(ph), 0.6f, 0.5f + 0.5f * std::cos(ph), 1});
                           ctx->PSSetShader(ps[i & 1], nullptr, 0);
                           ctx->PSSetShaderResources(0, 1, &tx[(i >> 1) & 1]);
                           ctx->OMSetBlendState(bl[(i >> 2) & 1], bf, 0xFFFFFFFFu);
                           ctx->RSSetState(rs[(i >> 3) & 1]);
                           ctx->DrawIndexed(6, 0, (i % (kGridCols * kGridRows)) * 4);
                       }
                   });
    g.release();
}

// ============================================================== stage 4: GPU ALU

void runAluStage(StageResult& st) {
    if (!g_r.fsVS) {
        failStage(st, g_r.fsError);
        return;
    }
    std::string err;
    ID3D11PixelShader* ps = g_r.makePS(mdeck_shaders::kAluPS, "gpu_alu_ps", err);
    ID3D11Buffer* cb = g_r.makeBuffer(32, D3D11_BIND_CONSTANT_BUFFER, nullptr, true);
    if (!ps || !cb) {
        failStage(st, ps ? std::string("constant buffer creation failed") : err);
        safeRelease(ps);
        safeRelease(cb);
        return;
    }
    st.drawsPerFrame = 1;
    const float bf[4] = {0, 0, 0, 0};
    runRenderStage(st, false, Color{0, 0, 0, 1}, "1 full-screen draw: 16-step FBM ray march + fog + 4 GGX lights", [&](double t) {
        auto* ctx = g_r.ctx;
        D3D11_MAPPED_SUBRESOURCE m{};
        if (SUCCEEDED(ctx->Map(cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
            float* f = static_cast<float*>(m.pData);
            f[0] = float(t);
            f[1] = float(g_r.width) / float(g_r.height);
            f[2] = float(g_r.width);
            f[3] = float(g_r.height);
            f[4] = f[5] = f[6] = f[7] = 0;
            ctx->Unmap(cb, 0);
        }
        g_r.bindFullscreen();
        ctx->PSSetShader(ps, nullptr, 0);
        ctx->PSSetConstantBuffers(0, 1, &cb);
        ctx->OMSetBlendState(g_r.blendOpaque, bf, 0xFFFFFFFFu);
        ctx->OMSetDepthStencilState(g_r.dsOff, 0);
        ctx->RSSetState(g_r.rsNoCull);
        ctx->Draw(3, 0);
    });
    st.extra.push_back({"mpix_per_s", double(g_r.width) * g_r.height * st.avgFps / 1e6});
    st.extra.push_back({"gpu_ms", st.avgMs});
    safeRelease(ps);
    safeRelease(cb);
}

// ============================================================== stage 5: bandwidth

void runBandwidthStage(StageResult& st) {
    if (!g_r.fsVS) {
        failStage(st, g_r.fsError);
        return;
    }
    std::string err;
    ID3D11PixelShader* ps = g_r.makePS(mdeck_shaders::kBandwidthPS, "gpu_bandwidth_ps", err);
    ID3D11Buffer* cb = g_r.makeBuffer(32, D3D11_BIND_CONSTANT_BUFFER, nullptr, true);
    if (!ps || !cb || !g_r.srv[0] || !g_r.srv[1] || !g_r.srv[2] || !g_r.srv[3]) {
        failStage(st, !ps ? err : std::string("bandwidth resources unavailable"));
        safeRelease(ps);
        safeRelease(cb);
        return;
    }
    st.drawsPerFrame = kBandwidthLayers;
    const float bf[4] = {0, 0, 0, 0};
    runRenderStage(st, false, Color{0, 0, 0, 1}, "8 blended full-screen layers x 4 texture samples (512^2 RGBA8)", [&](double t) {
        auto* ctx = g_r.ctx;
        g_r.bindFullscreen();
        ctx->PSSetShader(ps, nullptr, 0);
        ctx->PSSetConstantBuffers(0, 1, &cb);
        ctx->PSSetShaderResources(0, 4, g_r.srv);
        ctx->PSSetSamplers(0, 1, &g_r.sampLinear);
        ctx->OMSetDepthStencilState(g_r.dsOff, 0);
        ctx->RSSetState(g_r.rsNoCull);
        const float uvScale = float(g_r.width) / float(kBandwidthTexSize);
        for (int layer = 0; layer < kBandwidthLayers; ++layer) {
            ctx->OMSetBlendState(layer == 0 ? g_r.blendOpaque : g_r.blendAlpha, bf, 0xFFFFFFFFu);
            D3D11_MAPPED_SUBRESOURCE m{};
            if (SUCCEEDED(ctx->Map(cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
                float* f = static_cast<float*>(m.pData);
                float ph = float(t) * (0.05f + 0.01f * float(layer));
                f[0] = float(t);
                f[1] = float(layer) / float(kBandwidthLayers - 1);
                f[2] = uvScale;
                f[3] = layer == 0 ? 1.0f : 0.5f;
                f[4] = ph;
                f[5] = ph * 0.7f + float(layer) * 0.13f;
                f[6] = -ph * 0.4f;
                f[7] = ph * 1.3f + float(layer) * 0.29f;
                ctx->Unmap(cb, 0);
            }
            ctx->Draw(3, 0);
        }
    });
    // texels fetched (4 x RGBA8) + blended render-target read/write per pixel per layer
    const double bytesPerFrame = double(g_r.width) * g_r.height * kBandwidthLayers * (4.0 * 4.0 + 8.0);
    st.extra.push_back({"gbps", bytesPerFrame * st.avgFps / 1e9});
    st.extra.push_back({"layers", double(kBandwidthLayers)});
    safeRelease(ps);
    safeRelease(cb);
}

// ============================================================== stage 6: 3D scene

void runSceneStage(StageResult& st) {
    const D3D11_INPUT_ELEMENT_DESC layout[] = {
        {"POSITION", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"NORMAL", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 12, D3D11_INPUT_PER_VERTEX_DATA, 0},
    };
    std::string err;
    ID3D11InputLayout* il = nullptr;
    ID3D11VertexShader* vs = g_r.makeVS(mdeck_shaders::kSceneVS, "scene_vs", layout, 2, &il, err);
    ID3D11PixelShader* ps = vs ? g_r.makePS(mdeck_shaders::kScenePS, "scene_ps", err) : nullptr;
    // unit cube (-1..1), 24 vertices with face normals
    std::vector<CubeVertex> cv;
    std::vector<uint16_t> ci;
    const float n[6][3] = {{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}};
    for (int f = 0; f < 6; ++f) {
        Vec3 nn{n[f][0], n[f][1], n[f][2]};
        Vec3 a = std::fabs(nn.y) > 0.5f ? Vec3{1, 0, 0} : Vec3{0, 1, 0};
        Vec3 u = cross3(nn, a), v = cross3(nn, u);
        uint16_t base = uint16_t(cv.size());
        for (int k = 0; k < 4; ++k) {
            float su = (k & 1) ? 1.0f : -1.0f, sv = (k & 2) ? 1.0f : -1.0f;
            cv.push_back({nn.x + u.x * su + v.x * sv, nn.y + u.y * su + v.y * sv, nn.z + u.z * su + v.z * sv, nn.x, nn.y, nn.z});
        }
        const uint16_t q[6] = {0, 1, 2, 2, 1, 3};
        for (uint16_t k : q) ci.push_back(uint16_t(base + k));
    }
    ID3D11Buffer* vb = g_r.makeBuffer(UINT(cv.size() * sizeof(CubeVertex)), D3D11_BIND_VERTEX_BUFFER, cv.data(), false);
    ID3D11Buffer* ib = g_r.makeBuffer(UINT(ci.size() * sizeof(uint16_t)), D3D11_BIND_INDEX_BUFFER, ci.data(), false);
    ID3D11Buffer* cbFrame = g_r.makeBuffer(96, D3D11_BIND_CONSTANT_BUFFER, nullptr, true);
    ID3D11Buffer* cbObj = g_r.makeBuffer(48, D3D11_BIND_CONSTANT_BUFFER, nullptr, true);
    auto cleanup = [&]() {
        safeRelease(il);
        safeRelease(vs);
        safeRelease(ps);
        safeRelease(vb);
        safeRelease(ib);
        safeRelease(cbFrame);
        safeRelease(cbObj);
    };
    if (!vs || !ps || !vb || !ib || !cbFrame || !cbObj) {
        failStage(st, err.empty() ? std::string("scene resource creation failed") : err);
        cleanup();
        return;
    }
    // a city of 2,000 blocks on a 50 x 40 grid; ~12% of them move
    std::vector<SceneObject> objs;
    objs.reserve(kSceneObjects);
    Rng rng(2024);
    for (int i = 0; i < kSceneObjects; ++i) {
        int gx = i % 50, gz = i / 50;
        SceneObject o{};
        o.x = (float(gx) - 24.5f) * 3.2f + (rng.uniform() - 0.5f) * 0.6f;
        o.z = (float(gz) - 19.5f) * 3.2f + (rng.uniform() - 0.5f) * 0.6f;
        o.size = 0.5f + rng.uniform() * 0.7f;
        o.height = 0.6f + rng.uniform() * rng.uniform() * 6.0f;
        o.rot = rng.uniform() * 6.28f;
        o.phase = rng.uniform() * 6.28f;
        float tint = rng.uniform();
        o.r = 0.45f + 0.4f * tint;
        o.g = 0.45f + 0.3f * rng.uniform();
        o.b = 0.5f + 0.4f * (1.0f - tint);
        o.moving = rng.uniform() < 0.12f;
        objs.push_back(o);
    }
    st.drawsPerFrame = kSceneObjects + 1;
    const float bf[4] = {0, 0, 0, 0};
    runRenderStage(st, true, Color{0.55f, 0.65f, 0.80f, 1},
                   "3D city: 2,000 cube draws + ground, depth, 2 lights, moving camera & objects", [&](double t) {
                       auto* ctx = g_r.ctx;
                       float ang = float(t) * 0.35f;
                       Vec3 eye{std::sin(ang) * 75.0f, 22.0f + 6.0f * std::sin(float(t) * 0.5f), std::cos(ang) * 75.0f};
                       Vec3 at{std::sin(float(t) * 0.2f) * 10.0f, 2.0f, std::cos(float(t) * 0.25f) * 8.0f};
                       Mat4 vp = mul(perspectiveLH(1.047f, float(g_r.width) / float(g_r.height), 0.5f, 400.0f),
                                     lookAtLH(eye, at, {0, 1, 0}));
                       D3D11_MAPPED_SUBRESOURCE m{};
                       if (SUCCEEDED(ctx->Map(cbFrame, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
                           float* f = static_cast<float*>(m.pData);
                           memcpy(f, vp.m, sizeof(vp.m));
                           f[16] = eye.x;
                           f[17] = eye.y;
                           f[18] = eye.z;
                           f[19] = float(t);
                           f[20] = 0.4f;
                           f[21] = 0.8f;
                           f[22] = -0.3f;
                           f[23] = 0;
                           ctx->Unmap(cbFrame, 0);
                       }
                       UINT stride = sizeof(CubeVertex), offset = 0;
                       ctx->IASetInputLayout(il);
                       ctx->IASetVertexBuffers(0, 1, &vb, &stride, &offset);
                       ctx->IASetIndexBuffer(ib, DXGI_FORMAT_R16_UINT, 0);
                       ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
                       ctx->VSSetShader(vs, nullptr, 0);
                       ctx->PSSetShader(ps, nullptr, 0);
                       ID3D11Buffer* cbs[2] = {cbFrame, cbObj};
                       ctx->VSSetConstantBuffers(0, 2, cbs);
                       ctx->PSSetConstantBuffers(0, 1, &cbFrame);
                       ctx->OMSetBlendState(g_r.blendOpaque, bf, 0xFFFFFFFFu);
                       ctx->OMSetDepthStencilState(g_r.dsv ? g_r.dsOn : g_r.dsOff, 0);
                       ctx->RSSetState(g_r.rsNoCull);
                       auto drawObj = [&](float x, float y, float z, float size, float hscale, float rot, float r, float gg,
                                          float b, float checker) {
                           D3D11_MAPPED_SUBRESOURCE om{};
                           if (SUCCEEDED(ctx->Map(cbObj, 0, D3D11_MAP_WRITE_DISCARD, 0, &om))) {
                               float* f = static_cast<float*>(om.pData);
                               f[0] = x;
                               f[1] = y;
                               f[2] = z;
                               f[3] = size;
                               f[4] = std::sin(rot);
                               f[5] = std::cos(rot);
                               f[6] = hscale;
                               f[7] = 0;
                               f[8] = r;
                               f[9] = gg;
                               f[10] = b;
                               f[11] = checker;
                               ctx->Unmap(cbObj, 0);
                           }
                           ctx->DrawIndexed(36, 0, 0);
                       };
                       drawObj(0, -1.0f, 0, 100.0f, 0.01f, 0, 0.35f, 0.38f, 0.36f, 1.0f);  // ground slab
                       for (const SceneObject& o : objs) {
                           float x = o.x, z = o.z, y = o.height * o.size, rot = o.rot;
                           if (o.moving) {
                               float ph = float(t) * 1.4f + o.phase;
                               x += std::sin(ph) * 2.0f;
                               z += std::cos(ph * 0.8f) * 2.0f;
                               y += 1.5f + std::sin(ph * 2.0f) * 1.2f;
                               rot += float(t) * 1.5f;
                           }
                           drawObj(x, y, z, o.size, o.height, rot, o.r, o.g, o.b, 0.0f);
                       }
                   });
    cleanup();
}

// ============================================================== report

std::string jsonEscape(const std::string& s) {
    std::string o;
    o.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
        case '"': o += "\\\""; break;
        case '\\': o += "\\\\"; break;
        case '\n': o += "\\n"; break;
        case '\r': o += "\\r"; break;
        case '\t': o += "\\t"; break;
        default:
            if (c < 0x20) o += fmt("\\u%04x", c);
            else o += char(c);
        }
    }
    return o;
}

std::string jnum(double v) { return fmt("%.4f", finiteOr0(v)); }

struct Summary {
    std::string bottleneck = "unknown";
    std::vector<std::string> notes;
    double score = 0;
};

const StageResult* findStage(const char* id) {
    for (const auto& s : g_stages)
        if (s.id == id && s.ok) return &s;
    return nullptr;
}

Summary summarize() {
    Summary sm;
    const StageResult* cpu = findStage("cpu_fex");
    const StageResult* same = findStage("draw_same_state");
    const StageResult* churn = findStage("draw_state_churn");
    const StageResult* alu = findStage("gpu_alu_heavy");
    const StageResult* bw = findStage("gpu_bandwidth");
    const StageResult* scene = findStage("scene_3d_mixed");
    if (scene) {
        sm.bottleneck = scene->bottleneck;
    } else {
        int cpuVotes = 0, gpuVotes = 0;
        for (const auto& s : g_stages) {
            if (!s.ok || s.id == "cpu_fex") continue;
            cpuVotes += s.bottleneck == "cpu";
            gpuVotes += s.bottleneck == "gpu";
        }
        sm.bottleneck = cpuVotes > gpuVotes ? "cpu" : (gpuVotes > cpuVotes ? "gpu" : "balanced");
    }
    if (scene)
        sm.notes.push_back(fmt("Scene: %.1f fps avg, 1%% low %.1f, p95 %.2f ms, CPU submit %.2f of %.2f ms -> %s-bound",
                               scene->avgFps, scene->low1Fps, scene->p95Ms, scene->submitAvgMs, scene->avgMs,
                               scene->bottleneck.c_str()));
    if (same && churn) {
        double gain = churn->usPerDraw > 0 ? (churn->usPerDraw - same->usPerDraw) / churn->usPerDraw * 100.0 : 0;
        sm.notes.push_back(fmt("Draws: same-state %.2f us/draw (%.0f K/s), churn %.2f us/draw (%.0f K/s); state changes cost %.0f%%",
                               same->usPerDraw, same->kdrawsPerSec, churn->usPerDraw, churn->kdrawsPerSec, gain));
    }
    if (alu) sm.notes.push_back(fmt("GPU ALU: %.2f ms/frame (%.0f Mpix/s)", alu->avgMs, alu->extraValue("mpix_per_s")));
    if (bw) sm.notes.push_back(fmt("Bandwidth: %.1f GB/s effective over 8 layers", bw->extraValue("gbps")));
    if (cpu)
        sm.notes.push_back(fmt("CPU: L1 RMW %.2f ns/op, DRAM chase %.0f ns, prep 4k %.2f ms, %d-thread x%.2f",
                               cpu->extraValue("rmw_ns"), cpu->extraValue("chase_ns"), cpu->extraValue("prep_4k_ms"),
                               int(cpu->extraValue("mt_threads")), cpu->extraValue("mt_scaling")));
    if (sm.bottleneck == "cpu")
        sm.notes.push_back("Advice: CPU/translation bound - try FEX TSO=0 (if stable), fewer draw calls, MADEIRA_D3D11_MAX_LATENCY=3");
    else if (sm.bottleneck == "gpu")
        sm.notes.push_back("Advice: GPU bound - lower resolution, MetalFX 1.5x, DXMT FastMath, AI frame generation");
    else
        sm.notes.push_back("Advice: balanced - frame generation (GPU/AI adaptive 120Hz) gives the most headroom");
    // geometric-mean style score over render stages (fps), CPU stage via prep throughput
    double logSum = 0;
    int count = 0;
    for (const auto& s : g_stages) {
        if (!s.ok) continue;
        double v = s.id == "cpu_fex" ? (s.extraValue("prep_4k_ms") > 0 ? 1000.0 / s.extraValue("prep_4k_ms") / 10.0 : 0) : s.avgFps;
        if (v > 0) {
            logSum += std::log(v);
            ++count;
        }
    }
    sm.score = count ? std::exp(logSum / count) * 10.0 : 0;
    return sm;
}

std::string exeDirectory() {
    char path[MAX_PATH * 2] = {};
    DWORD n = GetModuleFileNameA(nullptr, path, sizeof(path) - 1);
    std::string p(path, n);
    size_t slash = p.find_last_of("\\/");
    return slash == std::string::npos ? std::string(".") : p.substr(0, slash);
}

bool writeFileAtomic(const std::string& path, const std::string& data) {
    std::string tmp = path + ".tmp";
    FILE* f = fopen(tmp.c_str(), "wb");
    if (!f) return false;
    size_t w = fwrite(data.data(), 1, data.size(), f);
    bool ok = w == data.size();
    ok = (fclose(f) == 0) && ok;
    if (!ok) {
        DeleteFileA(tmp.c_str());
        return false;
    }
    if (!MoveFileExA(tmp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DeleteFileA(path.c_str());
        if (!MoveFileA(tmp.c_str(), path.c_str())) return false;
    }
    return true;
}

std::string timestamp() {
    SYSTEMTIME t;
    GetLocalTime(&t);
    return fmt("%04u-%02u-%02uT%02u:%02u:%02u", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond);
}

bool envOn(const std::string& v) { return !v.empty() && v != "0"; }

void writeReports(const Summary& sm, bool completed, double totalSeconds) {
    const std::string fastmath = envValue("MADEIRA_DXMT_FASTMATH");
    const std::string tso = envValue("FEX_TSOENABLED");
    const std::string lat = envValue("MADEIRA_D3D11_MAX_LATENCY");
    const std::string framegen = envValue("MADEIRA_FRAMEGEN");
    const std::string probes = envValue("MADEIRA_PROBES");
    const std::string frameStats = envValue("MADEIRA_FRAME_STATS");
    SYSTEM_INFO si{};
    GetSystemInfo(&si);
    const std::string ts = timestamp();

    std::string j;
    j += "{\n";
    j += "  \"tool\": \"MDeckBench\",\n";
    j += fmt("  \"version\": \"%s\",\n  \"build\": %d,\n  \"schema\": %d,\n", kVersion, kBuild, kSchema);
    j += "  \"timestamp\": \"" + ts + "\",\n";
    j += "  \"label\": \"" + jsonEscape(g_opt.label) + "\",\n";
    j += std::string("  \"completed\": ") + (completed ? "true" : "false") + ",\n";
    j += std::string("  \"quick\": ") + (g_opt.quick ? "true" : "false") + ",\n";
    j += "  \"total_seconds\": " + jnum(totalSeconds) + ",\n";
    j += fmt("  \"resolution\": {\"width\": %d, \"height\": %d},\n", g_r.width, g_r.height);
    j += "  \"adapter\": \"" + jsonEscape(g_r.adapterName) + "\",\n";
    j += fmt("  \"feature_level\": \"%x\",\n", unsigned(g_r.featureLevel));
    j += "  \"swap_effect\": \"" + g_r.swapEffect + "\",\n";
    j += std::string("  \"depth_format\": \"") + (g_r.depthFormat == DXGI_FORMAT_D24_UNORM_S8_UINT ? "D24_UNORM_S8_UINT" : "D32_FLOAT") + "\",\n";
    j += "  \"shader_compiler\": \"" + jsonEscape(g_r.compiler.dllName) + "\",\n";
    j += fmt("  \"cpu_count\": %u,\n", unsigned(si.dwNumberOfProcessors));
    j += "  \"env\": {\n";
    j += std::string("    \"fastmath\": ") + (envOn(fastmath) ? "true" : "false") + ",\n";
    j += "    \"tso\": \"" + jsonEscape(tso.empty() ? std::string("default") : tso) + "\",\n";
    j += fmt("    \"max_latency\": %d,\n", lat.empty() ? 2 : atoi(lat.c_str()));
    j += "    \"framegen\": \"" + jsonEscape(framegen) + "\",\n";
    j += "    \"probes\": \"" + jsonEscape(probes) + "\",\n";
    j += "    \"frame_stats\": \"" + jsonEscape(frameStats) + "\",\n";
    j += "    \"raw\": {\"MADEIRA_DXMT_FASTMATH\": \"" + jsonEscape(fastmath) + "\", \"FEX_TSOENABLED\": \"" + jsonEscape(tso) +
         "\", \"MADEIRA_D3D11_MAX_LATENCY\": \"" + jsonEscape(lat) + "\"}\n";
    j += "  },\n";
    j += "  \"stages\": [\n";
    for (size_t i = 0; i < g_stages.size(); ++i) {
        const StageResult& s = g_stages[i];
        j += "    {";
        j += fmt("\"index\": %zu, ", i + 1);
        j += "\"id\": \"" + s.id + "\", \"title\": \"" + jsonEscape(s.title) + "\", ";
        j += std::string("\"ran\": ") + (s.ran ? "true" : "false") + ", ";
        j += std::string("\"ok\": ") + (s.ok ? "true" : "false") + ", ";
        j += "\"error\": \"" + jsonEscape(s.error) + "\", ";
        j += fmt("\"frames\": %zu, ", s.frameMs.size());
        j += "\"seconds\": " + jnum(s.seconds) + ", ";
        j += "\"avg_fps\": " + jnum(s.avgFps) + ", \"avg_ms\": " + jnum(s.avgMs) + ", ";
        j += "\"median_ms\": " + jnum(s.medianMs) + ", \"p95_ms\": " + jnum(s.p95Ms) + ", ";
        j += "\"low1_fps\": " + jnum(s.low1Fps) + ", \"submit_ms\": " + jnum(s.submitAvgMs) + ", ";
        j += fmt("\"draws_per_frame\": %d, ", s.drawsPerFrame);
        j += "\"kdraws_per_sec\": " + jnum(s.kdrawsPerSec) + ", \"us_per_draw\": " + jnum(s.usPerDraw) + ", ";
        j += "\"bottleneck\": \"" + s.bottleneck + "\", ";
        j += "\"metrics\": {";
        for (size_t k = 0; k < s.extra.size(); ++k) {
            j += "\"" + s.extra[k].first + "\": " + jnum(s.extra[k].second);
            if (k + 1 < s.extra.size()) j += ", ";
        }
        j += "}}";
        j += i + 1 < g_stages.size() ? ",\n" : "\n";
    }
    j += "  ],\n";
    j += "  \"summary\": {\"bottleneck\": \"" + sm.bottleneck + "\", \"score\": " + jnum(sm.score) + ", \"notes\": [";
    for (size_t i = 0; i < sm.notes.size(); ++i) {
        j += "\"" + jsonEscape(sm.notes[i]) + "\"";
        if (i + 1 < sm.notes.size()) j += ", ";
    }
    j += "]}\n}\n";

    std::string t;
    t += fmt("MDeckBench %s (Build %d)  %s\n", kVersion, kBuild, ts.c_str());
    t += fmt("Resolution %d x %d   adapter: %s   compiler: %s\n", g_r.width, g_r.height, g_r.adapterName.c_str(),
             g_r.compiler.dllName.empty() ? "none" : g_r.compiler.dllName.c_str());
    t += fmt("FastMath=%s  FEX_TSOENABLED=%s  MAX_LATENCY=%s  FRAMEGEN=%s  label=%s\n", fastmath.empty() ? "0" : fastmath.c_str(),
             tso.empty() ? "default" : tso.c_str(), lat.empty() ? "default(2)" : lat.c_str(), framegen.empty() ? "0" : framegen.c_str(),
             g_opt.label.empty() ? "-" : g_opt.label.c_str());
    t += fmt("Completed: %s%s   total %.1f s\n\n", completed ? "yes" : "no", g_opt.quick ? " (quick)" : "", totalSeconds);
    t += fmt("%-3s %-18s %9s %9s %9s %9s %9s %9s %8s %10s\n", "#", "stage", "avg fps", "avg ms", "median", "p95 ms", "1% low",
             "submit", "draws", "bottleneck");
    t += std::string(104, '-') + "\n";
    for (size_t i = 0; i < g_stages.size(); ++i) {
        const StageResult& s = g_stages[i];
        if (!s.ok) {
            t += fmt("%-3zu %-18s  FAILED: %s\n", i + 1, s.id.c_str(), s.error.empty() ? "not run" : s.error.c_str());
            continue;
        }
        if (s.id == "cpu_fex") {
            t += fmt("%-3zu %-18s  rmw %.2f ns/op | chase %.1f ns | stream %.2f GB/s | prep4k %.3f ms | %d thr x%.2f (%.2f -> %.2f Mobj/s)\n",
                     i + 1, s.id.c_str(), s.extraValue("rmw_ns"), s.extraValue("chase_ns"), s.extraValue("stream_gbs"),
                     s.extraValue("prep_4k_ms"), int(s.extraValue("mt_threads")), s.extraValue("mt_scaling"),
                     s.extraValue("st_mobj_s"), s.extraValue("mt_mobj_s"));
            continue;
        }
        t += fmt("%-3zu %-18s %9.1f %9.2f %9.2f %9.2f %9.1f %9.2f %8d %10s\n", i + 1, s.id.c_str(), s.avgFps, s.avgMs, s.medianMs,
                 s.p95Ms, s.low1Fps, s.submitAvgMs, s.drawsPerFrame, s.bottleneck.c_str());
    }
    t += "\nSummary (bottleneck: " + sm.bottleneck + fmt(", score %.0f)\n", sm.score);
    for (const auto& n : sm.notes) t += "  - " + n + "\n";

    const std::string dir = exeDirectory();
    const std::string jp = dir + "\\MDeckBench_report.json", tp = dir + "\\MDeckBench_report.txt";
    bool okJ = writeFileAtomic(jp, j), okT = writeFileAtomic(tp, t);
    logLine("report %s: %s", okJ ? "written" : "FAILED", jp.c_str());
    logLine("report %s: %s", okT ? "written" : "FAILED", tp.c_str());
}

// ============================================================== results page

void drawResults(const Summary& sm, double remaining) {
    Renderer& r = g_r;
    r.beginFrame(Color{0.03f, 0.04f, 0.07f, 1}, false);
    const float sTitle = r.width >= 1100 ? 2.0f : 1.0f;
    const float s = r.width >= 1600 ? 2.0f : 1.0f;
    const float W = float(r.width);
    const float lh = 8.0f * s * 1.9f;
    float y = 14.0f * s;
    r.text(16 * s, y, sTitle * 1.5f, "MDeckBench results", kWhite);
    std::string sub = fmt("%d x %d  |  %s  |  bottleneck: %s  |  score %.0f", r.width, r.height, r.adapterName.c_str(),
                          sm.bottleneck.c_str(), sm.score);
    y += 8.0f * sTitle * 1.5f + 8.0f * s;
    r.text(16 * s, y, s, sub.substr(0, size_t(std::max(10.0f, W / (8 * s) - 4))), kDim);
    y += lh * 1.5f;

    double maxFps = 1;
    for (const auto& st : g_stages)
        if (st.ok && st.id != "cpu_fex") maxFps = std::max(maxFps, st.avgFps);
    const float labelW = 8 * s * 20;
    const float barX = 16 * s + labelW;
    const float barW = std::max(40.0f, W * 0.28f);
    const float valX = barX + barW + 10 * s;
    const size_t valMaxChars = size_t(std::max(12.0f, (W - valX - 16 * s) / (8 * s)));
    for (size_t i = 0; i < g_stages.size(); ++i) {
        const StageResult& st = g_stages[i];
        r.text(16 * s, y, s, fmt("%zu %s", i + 1, st.id.c_str()), kWhite);
        r.rect(barX, y - 3 * s, barW, 8 * s + 6 * s, Color{1, 1, 1, 0.06f});
        if (!st.ok) {
            std::string errTxt = "FAILED: " + st.error;
            if (errTxt.size() > valMaxChars) errTxt.resize(valMaxChars);
            r.text(valX, y, s, errTxt, kBad);
        } else if (st.id == "cpu_fex") {
            double v = st.extraValue("prep_4k_ms");
            float frac = float(std::min(1.0, v > 0 ? 0.25 / v : 0.0));
            r.rect(barX, y - 3 * s, barW * std::max(0.02f, frac), 8 * s + 6 * s, kWarn);
            std::string txt = fmt("prep4k %.2f ms  rmw %.2f ns  x%.2f MT", v, st.extraValue("rmw_ns"), st.extraValue("mt_scaling"));
            if (txt.size() > valMaxChars) txt.resize(valMaxChars);
            r.text(valX, y, s, txt, kDim);
        } else {
            float frac = float(st.avgFps / maxFps);
            Color c = st.bottleneck == "cpu" ? kWarn : (st.bottleneck == "gpu" ? kAccent : kGood);
            r.rect(barX, y - 3 * s, barW * std::max(0.02f, frac), 8 * s + 6 * s, c);
            std::string txt = fmt("%6.1f fps  1%% %5.1f  p95 %5.2f ms  %s", st.avgFps, st.low1Fps, st.p95Ms, st.bottleneck.c_str());
            if (txt.size() > valMaxChars) txt.resize(valMaxChars);
            r.text(valX, y, s, txt, kDim);
        }
        y += lh * 1.35f;
    }
    y += lh * 0.6f;
    r.text(16 * s, y, s, "Diagnosis", kAccent);
    y += lh;
    const size_t maxChars = size_t(std::max(10.0f, W / (8 * s) - 5));
    for (const auto& n : sm.notes) {
        std::string line = n;
        while (!line.empty() && y < float(r.height) - lh * 2.5f) {
            r.text(20 * s, y, s, line.substr(0, maxChars), kWhite);
            line = line.size() > maxChars ? "  " + line.substr(maxChars) : std::string();
            y += lh;
        }
    }
    std::string hint = remaining > 0 ? fmt("ESC / Click to exit  (auto exit in %.0f s)", std::ceil(remaining)) : "ESC / Click to exit";
    r.text(16 * s, float(r.height) - lh * 1.3f, s, hint, kGood);
    const std::string rptPath = "Reports: C:\\Tools\\MDeckBench_report.json / .txt";
    r.text(W - r.textWidth(s, rptPath) - 16 * s, float(r.height) - lh * 1.3f, s, rptPath, kDim);
    r.flushHud();
    r.present();
}

void parseArgs(int argc, char** argv) {
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--quick") g_opt.quick = true;
        else if (a == "--auto-exit") g_opt.autoExit = true;
        else if (a == "--width" && i + 1 < argc) g_opt.width = atoi(argv[++i]);
        else if (a == "--height" && i + 1 < argc) g_opt.height = atoi(argv[++i]);
        else if (a == "--label" && i + 1 < argc) g_opt.label = argv[++i];
        else logLine("ignoring unknown argument '%s'", a.c_str());
    }
    if (g_opt.label.size() > 120) g_opt.label.resize(120);
}

HWND createMainWindow() {
    WNDCLASSEXA wc{};
    wc.cbSize = sizeof(wc);
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = wndProc;
    wc.hInstance = GetModuleHandleA(nullptr);
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    wc.hbrBackground = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
    wc.lpszClassName = "MDeckBenchWindow";
    RegisterClassExA(&wc);
    int sw = GetSystemMetrics(SM_CXSCREEN), sh = GetSystemMetrics(SM_CYSCREEN);
    if (sw <= 0 || sh <= 0) {
        sw = 1280;
        sh = 720;
    }
    HWND hwnd = nullptr;
    if (g_opt.width > 0 && g_opt.height > 0) {
        RECT rc{0, 0, g_opt.width, g_opt.height};
        AdjustWindowRect(&rc, WS_OVERLAPPEDWINDOW, FALSE);
        hwnd = CreateWindowExA(0, wc.lpszClassName, "MDeckBench", WS_OVERLAPPEDWINDOW | WS_VISIBLE, CW_USEDEFAULT, CW_USEDEFAULT,
                               rc.right - rc.left, rc.bottom - rc.top, nullptr, nullptr, wc.hInstance, nullptr);
    } else {
        // borderless, covering the whole virtual monitor (mdeck's chosen resolution)
        hwnd = CreateWindowExA(WS_EX_APPWINDOW, wc.lpszClassName, "MDeckBench", WS_POPUP | WS_VISIBLE, 0, 0, sw, sh, nullptr,
                               nullptr, wc.hInstance, nullptr);
    }
    if (hwnd) {
        ShowWindow(hwnd, SW_SHOW);
        UpdateWindow(hwnd);
        SetForegroundWindow(hwnd);
        SetFocus(hwnd);
    }
    return hwnd;
}

} // namespace

int main(int argc, char** argv) {
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    g_qpcInv = 1.0 / double(f.QuadPart);
    parseArgs(argc, argv);
    timeBeginPeriod(1);
    SetProcessDPIAware();
    logLine("MDeckBench %s (Build %d) starting%s%s label='%s'", kVersion, kBuild, g_opt.quick ? " --quick" : "",
            g_opt.autoExit ? " --auto-exit" : "", g_opt.label.c_str());

    const char* ids[6] = {"cpu_fex", "draw_same_state", "draw_state_churn", "gpu_alu_heavy", "gpu_bandwidth", "scene_3d_mixed"};
    const char* titles[6] = {"FEX CPU & memory ordering", "DXMT 4,000 same-state draws", "DXMT 3,000 state-churn draws",
                             "GPU ALU heavy (PBR ray march)", "GPU texture bandwidth", "3D scene (2,000 draws + depth)"};
    for (int i = 0; i < 6; ++i) {
        StageResult s;
        s.id = ids[i];
        s.title = titles[i];
        g_stages.push_back(s);
    }

    HWND hwnd = createMainWindow();
    if (!hwnd) {
        logLine("CreateWindow failed (error %lu)", static_cast<unsigned long>(GetLastError()));
        for (auto& s : g_stages) s.error = "window creation failed";
        writeReports(Summary{}, false, 0);
        timeEndPeriod(1);
        return 2;
    }
    pumpMessages();
    RECT rc{};
    GetClientRect(hwnd, &rc);
    int w = rc.right - rc.left, h = rc.bottom - rc.top;
    if (!g_r.init(hwnd, w, h)) {
        logLine("Direct3D 11 initialisation failed");
        for (auto& s : g_stages) s.error = "D3D11 device creation failed";
        writeReports(Summary{}, false, 0);
        DestroyWindow(hwnd);
        timeEndPeriod(1);
        return 2;
    }
    g_pendingW = g_r.width;
    g_pendingH = g_r.height;
    logLine("device: %s  feature level %x  %d x %d  swap=%s depth=%s", g_r.adapterName.c_str(), unsigned(g_r.featureLevel), g_r.width,
            g_r.height, g_r.swapEffect.c_str(), g_r.depthFormat == DXGI_FORMAT_D24_UNORM_S8_UINT ? "D24S8" : "D32F");
    if (!g_r.hudError.empty()) logLine("HUD unavailable (stages still run): %s", g_r.hudError.c_str());

    const double t0 = nowSec();
    typedef void (*StageFn)(StageResult&);
    StageFn fns[6] = {runCpuStage, runSameStateStage, runChurnStage, runAluStage, runBandwidthStage, runSceneStage};
    for (int i = 0; i < 6 && !g_quit && !g_r.deviceLost; ++i) {
        g_stageIndex = i;
        logLine("stage %d/6 %s: %s", i + 1, g_stages[size_t(i)].id.c_str(), g_stages[size_t(i)].title.c_str());
        fns[i](g_stages[size_t(i)]);
    }
    const bool completed = !g_quit && !g_r.deviceLost;
    for (auto& s : g_stages)
        if (!s.ran && s.error.empty()) s.error = g_quit ? "interrupted" : "not run";
    const double total = nowSec() - t0;
    Summary sm = summarize();
    writeReports(sm, completed, total);
    logLine("summary: bottleneck=%s score=%.0f completed=%d total=%.1fs", sm.bottleneck.c_str(), sm.score, completed ? 1 : 0, total);
    for (const auto& n : sm.notes) logLine("  %s", n.c_str());

    // results page: until ESC / click / close (or 4 s with --auto-exit)
    if (!g_r.deviceLost && !g_quit) {
        g_clicked = false;
        const double shown = nowSec();
        while (pumpMessages() && !g_clicked && !g_r.deviceLost) {
            double remaining = g_opt.autoExit ? 4.0 - (nowSec() - shown) : 0;
            if (g_opt.autoExit && remaining <= 0) break;
            drawResults(sm, remaining);
            Sleep(16);
        }
    }
    g_r.shutdown();
    DestroyWindow(hwnd);
    pumpMessages();
    timeEndPeriod(1);
    logLine("exit (%s)", completed ? "completed" : "interrupted");
    return completed ? 0 : 1;
}
