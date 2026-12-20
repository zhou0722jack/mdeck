// SPDX-License-Identifier: GPL-3.0-or-later
#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Coordinates refer to the cropped painting, independent of the screen aspect ratio.
static float2 nightVortex(float2 p, float2 center, float radius) {
    float2 q = (p - center) / radius;
    float r2 = dot(q, q);
    return float2(-q.y, q.x) * 2.5f * exp(-1.6f * r2);
}

static float nightStar(float2 p, float2 center, float radius, float seed, float t) {
    float2 d = (p - center) / radius;
    float r2 = dot(d, d);
    return exp(-r2 * 1.7f) * (0.66f + 0.34f * sin(t * 1.48f + seed));
}

[[ stitchable ]] half4 deckNightSky(float2 pos, SwiftUI::Layer layer, float2 size,
                                     float t, float tone, float flow, float stars, float gloss, float pan) {
    const float2 extent = float2(708, 561);
    float scale = max(max(size.x / extent.x, size.y / extent.y), 0.001f);
    float2 p = (pos - size * 0.5f) / scale + extent * 0.5f + float2(6, 3);
    // Fade to still paint along the silhouette of the cypress and the ridgeline.
    float ridge = 375.0f - 0.22f * max(0.0f, p.x - 370.0f) + 15.0f * sin(p.x * 0.022f);
    float sky = 1.0f - smoothstep(ridge - 34.0f, ridge, p.y);
    float tree = 6.0f + max(0.0f, p.y - 26.0f) * 0.112f;
    sky *= smoothstep(tree, tree + 14.0f, abs(p.x - 142.0f));
    float2 edge = min(pos, size - pos);
    float feather = smoothstep(0.0f, 45.0f, min(edge.x, edge.y));
    float2 drift = float2(7.0f * sin(t * 0.36f), 4.0f * cos(t * 0.42f)) * pan;
    float2 wind = float2(0.39f, 0.22f * sin(p.x * 0.024f + p.y * 0.011f));
    wind += nightVortex(p, float2(392, 177), 87.0f);
    wind -= nightVortex(p, float2(316, 209), 47.0f);
    wind += nightVortex(p, float2(499, 267), 56.0f);
    float2 velocity = clamp(wind, -1.4f, 1.4f) * sky * flow * 17.0f;
    float phase = fract(t * 0.185f + p.x * 0.001f + p.y * 0.0008f);
    float2 base = pos + drift * feather;
    half4 a = layer.sample(base - velocity * ((phase - 0.5f) * feather));
    half4 b = layer.sample(base - velocity * ((fract(phase + 0.5f) - 0.5f) * feather));
    float blend = 0.5f - 0.5f * cos(phase * 6.2831853f);
    float3 rgb = mix(float3(b.rgb), float3(a.rgb), blend);
    float light = nightStar(p, float2(77,25), 41, 1, t) + nightStar(p, float2(169,101), 32, 2, t)
                + nightStar(p, float2(255,302), 52, 4, t) + nightStar(p, float2(437,52), 50, 5, t)
                + nightStar(p, float2(509,132), 38, 8, t) + nightStar(p, float2(653,99), 80, 9, t)
                + nightStar(p, float2(234,186), 27, 6, t) + nightStar(p, float2(95,274), 25, 7, t);
    rgb += float3(0.36f, 0.27f, 0.11f) * light * stars;
    float beam = (pos.x + 0.4f * pos.y) / max(1.0f, size.x + 0.4f * size.y) - 0.5f - 0.77f * sin(t * 0.38f);
    rgb += float3(0.13f, 0.17f, 0.20f) * exp(-90.0f * beam * beam) * gloss;
    float gray = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    if (tone == 1.0f) rgb *= float3(0.50f, 0.67f, 0.94f);
    if (tone == 2.0f) rgb = mix(rgb, gray * float3(1.34f, 1.03f, 0.64f), 0.76f);
    if (tone == 3.0f) rgb = gray * float3(0.93f, 0.98f, 1.05f);
    return half4(half3(saturate(rgb)), 1.0h);
}
