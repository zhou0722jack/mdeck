// MDeckBench — HLSL sources (compiled at run time through d3dcompiler_47.dll).
//
// Every shader stays inside the Shader Model 4.0 subset that Wine's
// vkd3d-shader HLSL front end and DXMT's airconv (DXBC -> Metal) handle
// reliably: flat cbuffers of float4 (no structs inside cbuffers), plain
// Texture2D/SamplerState bindings, SV_Position/TEXCOORDn/COLOR0/SV_Target
// semantics, basic intrinsics and fixed-count loops. No switch, no SM5-only
// syntax, no struct-valued ternaries, no matrix types.
#pragma once

namespace mdeck_shaders {

// ---------------------------------------------------------------- HUD (2D text + rectangles)
static const char kHudVS[] = R"HLSL(
struct VSOut
{
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
    float4 col : COLOR0;
};

VSOut main(float2 pos : POSITION, float2 uv : TEXCOORD0, float4 col : COLOR0)
{
    VSOut vo;
    vo.pos = float4(pos, 0.0, 1.0);
    vo.uv = uv;
    vo.col = col;
    return vo;
}
)HLSL";

static const char kHudPS[] = R"HLSL(
Texture2D tex0 : register(t0);
SamplerState samp0 : register(s0);

struct VSOut
{
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
    float4 col : COLOR0;
};

float4 main(VSOut vi) : SV_Target
{
    float a = tex0.Sample(samp0, vi.uv).a;
    return float4(vi.col.rgb, vi.col.a * a);
}
)HLSL";

// ---------------------------------------------------------------- Stage 2/3: draw-call grid
static const char kGridVS[] = R"HLSL(
cbuffer CB0 : register(b0)
{
    float4 u0;
    float4 u1;
};

struct VSOut
{
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
    float4 col : COLOR0;
};

VSOut main(float2 pos : POSITION, float2 uv : TEXCOORD0)
{
    VSOut vo;
    float2 p = pos * u0.z + u0.xy;
    vo.pos = float4(p, 0.0, 1.0);
    vo.uv = uv + u0.ww;
    vo.col = u1;
    return vo;
}
)HLSL";

static const char kGridPSA[] = R"HLSL(
Texture2D tex0 : register(t0);
SamplerState samp0 : register(s0);

struct VSOut
{
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
    float4 col : COLOR0;
};

float4 main(VSOut vi) : SV_Target
{
    float4 t = tex0.Sample(samp0, vi.uv);
    return float4(t.rgb * vi.col.rgb, 1.0);
}
)HLSL";

static const char kGridPSB[] = R"HLSL(
Texture2D tex0 : register(t0);
SamplerState samp0 : register(s0);

struct VSOut
{
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
    float4 col : COLOR0;
};

float4 main(VSOut vi) : SV_Target
{
    float4 t = tex0.Sample(samp0, vi.uv * 2.0);
    float3 c = t.bgr * vi.col.rgb * 0.8 + 0.1;
    return float4(c, 0.85);
}
)HLSL";

// ---------------------------------------------------------------- Full-screen triangle
static const char kFullscreenVS[] = R"HLSL(
struct VSOut
{
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
};

VSOut main(float2 pos : POSITION)
{
    VSOut vo;
    vo.pos = float4(pos, 0.0, 1.0);
    vo.uv = pos * float2(0.5, -0.5) + 0.5;
    return vo;
}
)HLSL";

// ---------------------------------------------------------------- Stage 4: GPU ALU heavy
// Height-field ray march (16 steps of 5-octave FBM) + volumetric fog +
// 4 point lights with GGX specular, moving camera. One draw, zero CPU cost.
static const char kAluPS[] = R"HLSL(
cbuffer CB0 : register(b0)
{
    float4 u0;
    float4 u1;
};

struct VSOut
{
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
};

float hash21(float2 p)
{
    float3 p3 = frac(float3(p.x, p.y, p.x) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return frac((p3.x + p3.y) * p3.z);
}

float noise2(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 w = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return lerp(lerp(a, b, w.x), lerp(c, d, w.x), w.y);
}

float fbm(float2 p)
{
    float s = 0.0;
    float a = 0.5;
    for (int k = 0; k < 5; k++)
    {
        s += a * noise2(p);
        p = p * 2.03 + float2(1.7, 9.2);
        a *= 0.5;
    }
    return s;
}

float ggx(float3 n, float3 v, float3 l, float rough)
{
    float3 hv = v + l;
    float3 h = hv / max(sqrt(dot(hv, hv)), 0.0001);
    float nh = max(dot(n, h), 0.0);
    float nl = max(dot(n, l), 0.0);
    float nv = max(dot(n, v), 0.001);
    float a = rough * rough;
    float a2 = a * a;
    float d = nh * nh * (a2 - 1.0) + 1.0;
    float dd = a2 / (3.14159 * d * d + 0.0001);
    float k = (rough + 1.0) * (rough + 1.0) * 0.125;
    float g = (nl / (nl * (1.0 - k) + k)) * (nv / (nv * (1.0 - k) + k));
    float om = saturate(1.0 - max(dot(h, v), 0.0));
    float om2 = om * om;
    float f = 0.04 + 0.96 * om2 * om2 * om;
    return dd * g * f / (4.0 * nl * nv + 0.001);
}

float4 main(VSOut vi) : SV_Target
{
    float t = u0.x;
    float2 sp = vi.uv * 2.0 - 1.0;
    sp.x *= u0.y;
    sp.y = -sp.y;
    float3 ro = float3(sin(t * 0.3) * 3.0, 1.6 + sin(t * 0.5) * 0.3, cos(t * 0.3) * 3.0 - 4.0 + t * 0.4);
    float3 ta = float3(0.0, 0.6, t * 0.4);
    float3 fw = normalize(ta - ro);
    float3 rt = normalize(float3(fw.z, 0.0, -fw.x));
    float3 up = float3(rt.y * fw.z - rt.z * fw.y, rt.z * fw.x - rt.x * fw.z, rt.x * fw.y - rt.y * fw.x);
    float3 rd = normalize(fw * 1.6 + rt * sp.x + up * sp.y);

    float dist = 0.2;
    float fog = 0.0;
    float3 fogCol = float3(0.0, 0.0, 0.0);
    for (int s = 0; s < 16; s++)
    {
        float3 p = ro + rd * dist;
        float h = fbm(p.xz * 0.7) * 1.2;
        float dh = p.y - h;
        float dens = exp(-max(p.y, 0.0) * 1.5) * 0.08;
        fog += dens;
        fogCol += dens * float3(0.6, 0.7, 0.9) * (0.6 + 0.4 * sin(t + p.x * 0.5));
        dist += max(dh * 0.6, 0.12);
    }

    float3 pos = ro + rd * dist;
    float e = 0.05;
    float hc = fbm(pos.xz * 0.7) * 1.2;
    float hx = fbm((pos.xz + float2(e, 0.0)) * 0.7) * 1.2;
    float hz = fbm((pos.xz + float2(0.0, e)) * 0.7) * 1.2;
    float3 n = normalize(float3(hc - hx, e, hc - hz));
    float3 v = -rd;
    float3 albedo = lerp(float3(0.35, 0.30, 0.25), float3(0.20, 0.45, 0.20), saturate(fbm(pos.xz * 3.0)));
    float rough = 0.35 + 0.4 * noise2(pos.xz * 5.0);

    float3 col = albedo * 0.08;
    for (int li = 0; li < 4; li++)
    {
        float fi = (float)li;
        float3 lp = float3(sin(t * 0.7 + fi * 1.57) * 4.0, 2.5 + fi * 0.3, cos(t * 0.7 + fi * 1.57) * 4.0 + t * 0.4);
        float3 ld = lp - pos;
        float dl = max(sqrt(dot(ld, ld)), 0.001);
        float3 l = ld / dl;
        float att = 1.0 / (1.0 + 0.15 * dl * dl);
        float3 lc = float3(0.5 + 0.5 * sin(fi * 2.1), 0.5 + 0.5 * sin(fi * 2.1 + 2.0), 0.5 + 0.5 * sin(fi * 2.1 + 4.0)) * 6.0;
        float nl = max(dot(n, l), 0.0);
        col += (albedo * 0.3183 + ggx(n, v, l, rough)) * lc * nl * att;
    }

    float fogAmt = saturate(1.0 - exp(-fog));
    col = lerp(col, fogCol / max(fog, 0.001), fogAmt * 0.6);
    col = col / (col + 1.0);
    col = pow(max(saturate(col), float3(0.0001, 0.0001, 0.0001)), float3(0.4545, 0.4545, 0.4545));
    return float4(col, 1.0);
}
)HLSL";

// ---------------------------------------------------------------- Stage 5: texture bandwidth
static const char kBandwidthPS[] = R"HLSL(
cbuffer CB0 : register(b0)
{
    float4 u0;
    float4 u1;
};

Texture2D tex0 : register(t0);
Texture2D tex1 : register(t1);
Texture2D tex2 : register(t2);
Texture2D tex3 : register(t3);
SamplerState samp0 : register(s0);

struct VSOut
{
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
};

float4 main(VSOut vi) : SV_Target
{
    float2 uv = vi.uv * u0.z;
    float4 a = tex0.Sample(samp0, uv + u1.xy);
    float4 b = tex1.Sample(samp0, uv * 1.37 + u1.zw);
    float4 c = tex2.Sample(samp0, uv * 0.73 - u1.yx);
    float4 d = tex3.Sample(samp0, uv * 1.11 + u1.wz);
    float4 m = (a + b + c + d) * 0.25;
    return float4(m.rgb * (0.75 + 0.25 * u0.y), u0.w);
}
)HLSL";

// ---------------------------------------------------------------- Stage 6: 3D scene
static const char kSceneVS[] = R"HLSL(
cbuffer CB0 : register(b0)
{
    float4 u0;
    float4 u1;
    float4 u2;
    float4 u3;
    float4 u4;
    float4 u5;
};

cbuffer CB1 : register(b1)
{
    float4 o0;
    float4 o1;
    float4 o2;
};

struct VSOut
{
    float4 pos : SV_Position;
    float3 wpos : TEXCOORD0;
    float3 nrm : TEXCOORD1;
    float4 col : COLOR0;
};

VSOut main(float3 pos : POSITION, float3 nrm : NORMAL)
{
    VSOut vo;
    float3 p = pos * float3(o0.w, o0.w * o1.z, o0.w);
    float3 r = float3(p.x * o1.y - p.z * o1.x, p.y, p.x * o1.x + p.z * o1.y);
    float3 w = r + o0.xyz;
    float3 n = float3(nrm.x * o1.y - nrm.z * o1.x, nrm.y, nrm.x * o1.x + nrm.z * o1.y);
    float4 wp = float4(w, 1.0);
    vo.pos = float4(dot(u0, wp), dot(u1, wp), dot(u2, wp), dot(u3, wp));
    vo.wpos = w;
    vo.nrm = n;
    vo.col = o2;
    return vo;
}
)HLSL";

static const char kScenePS[] = R"HLSL(
cbuffer CB0 : register(b0)
{
    float4 u0;
    float4 u1;
    float4 u2;
    float4 u3;
    float4 u4;
    float4 u5;
};

struct VSOut
{
    float4 pos : SV_Position;
    float3 wpos : TEXCOORD0;
    float3 nrm : TEXCOORD1;
    float4 col : COLOR0;
};

float4 main(VSOut vi) : SV_Target
{
    float3 n = normalize(vi.nrm);
    float3 vd = u4.xyz - vi.wpos;
    float vlen = sqrt(dot(vd, vd));
    float3 v = vd / max(vlen, 0.001);
    float3 l1 = normalize(u5.xyz);
    float3 h1v = l1 + v;
    float3 h1 = h1v / max(sqrt(dot(h1v, h1v)), 0.0001);
    float diff1 = max(dot(n, l1), 0.0);
    float spec1 = pow(max(dot(n, h1), 0.0001), 48.0) * 0.5;

    float3 lp = float3(sin(u4.w * 0.8) * 25.0, 8.0, cos(u4.w * 0.8) * 25.0);
    float3 ld = lp - vi.wpos;
    float dd = dot(ld, ld);
    float3 l2 = ld / sqrt(max(dd, 0.0001));
    float diff2 = max(dot(n, l2), 0.0) * 60.0 / (dd + 1.0);

    float ao = saturate(0.35 + vi.wpos.y * 0.2);
    float shadow = 0.55 + 0.45 * saturate(vi.wpos.y * 0.5 + n.y * 0.5);
    float cell = frac(floor(vi.wpos.x * 0.5) * 0.5 + floor(vi.wpos.z * 0.5) * 0.5);
    float checker = 0.85 + 0.15 * floor(cell * 2.0);
    float3 base = vi.col.rgb * lerp(1.0, checker, vi.col.a);

    float3 col = base * (0.18 * ao + diff1 * 0.8 * shadow) + diff2 * float3(1.0, 0.75, 0.5) * base + spec1 * shadow;
    float fog = saturate(1.0 - exp(-vlen * 0.012));
    col = lerp(col, float3(0.55, 0.65, 0.80), fog);
    return float4(pow(max(saturate(col), float3(0.0001, 0.0001, 0.0001)), float3(0.4545, 0.4545, 0.4545)), 1.0);
}
)HLSL";

} // namespace mdeck_shaders
