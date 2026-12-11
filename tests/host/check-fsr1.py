#!/usr/bin/env python3
"""Host checks for the unified MetalFX / AMD FSR 1.0 upscaler (D3D12, D3D11,
D3D10, D3D9 32/64-bit, and OpenGL EAGL/Zink/wined3d).

1. Extracts embedded MSL 3.0 shaders from app/Madeira/Winios/MadeiraFSR1.m and
   compiles them with Apple's iOS Metal compiler under -Wall -Wextra -Werror.
2. Compiles app/Madeira/Winios/MadeiraFSR1.m and app/Madeira/Winios/WiniosGL.m
   against the iOS SDK (arm64, ARC).
3. Verifies build/dxmt-patches/0002-fsr1-upscaler-hooks.patch applies cleanly to
   the clean dxmt submodule, and app/Madeira/libdxmt_combined.a exports all 7
   madeira_fsr_* weak hooks via winemetal_unix.o.
4. Verifies Xcode project registration, WiniosGL / ContentView / Library /
   WineProcessBridge wiring, and 6-language Localizable.xcstrings completeness.
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
failures: list[str] = []


def check(cond: bool, msg: str) -> None:
    if cond:
        print(f"ok: {msg}")
    else:
        print(f"FAIL: {msg}", file=sys.stderr)
        failures.append(msg)


def find_dev_env() -> dict[str, str]:
    env = dict(os.environ)
    for cand in (
        env.get("DEVELOPER_DIR"),
        "/Applications/Xcode-beta.app/Contents/Developer",
        "/Applications/Xcode.app/Contents/Developer",
    ):
        if cand and pathlib.Path(cand).exists():
            env["DEVELOPER_DIR"] = cand
            break
    return env


def extract_msl(source: str) -> str:
    m = re.search(
        r"// === MADEIRA_FSR1_MSL_BEGIN ===(.*?)// === MADEIRA_FSR1_MSL_END ===",
        source,
        re.S,
    )
    if not m:
        return ""
    lines: list[str] = []
    for raw in m.group(1).splitlines():
        s = raw.strip()
        if s.startswith("@"):
            s = s[1:]
        if s.startswith('"') and s.endswith('"'):
            lines.append(s[1:-1].replace("\\n", "\n"))
    return "".join(lines)


def main() -> int:
    env = find_dev_env()
    # Optional app hooks are genuinely absent in the standalone scaler harness.
    # Darwin needs an explicit allow-list for these weak, NULL-checked imports.
    weak_hooks = [f"-Wl,-U,_{name}" for name in
                  ("madeira_fg_hook_enabled", "madeira_fg_unwrap_offscreen_if_needed", "madeira_get_vsync_locked")]
    fsr_m_path = ROOT / "app/Madeira/Winios/MadeiraFSR1.m"
    fsr_h_path = ROOT / "app/Madeira/Winios/MadeiraFSR1.h"
    gl_m_path = ROOT / "app/Madeira/Winios/WiniosGL.m"
    patch_path = ROOT / "build/dxmt-patches/0002-fsr1-upscaler-hooks.patch"
    pbx_path = ROOT / "app/Madeira.xcodeproj/project.pbxproj"
    lib_swift_path = ROOT / "app/Madeira/Library.swift"
    content_swift_path = ROOT / "app/Madeira/ContentView.swift"
    bridge_m_path = ROOT / "app/Madeira/WineProcessBridge.m"
    xcstrings_path = ROOT / "app/Madeira/Localizable.xcstrings"
    dxmt_archive = ROOT / "app/Madeira/libdxmt_combined.a"

    fsr_m = fsr_m_path.read_text()
    winios_m_path = ROOT / "app/Madeira/Winios/Winios.m"
    winios_h_path = ROOT / "app/Madeira/Winios/Winios.h"
    msl = extract_msl(fsr_m)
    expected_kernels = (
        "fsr1_easu",
        "fsr1_rcas",
        "fsr1_flip_y",
        "fsr1_copy_vs",
        "fsr1_copy_fs",
        "scale_nearest",
        "scale_bilinear",
        "scale_area",
        "scale_bicubic",
        "scale_lanczos",
        "scale_nis",
    )
    check(
        all(fn in msl for fn in expected_kernels),
        f"embedded MSL source defines all {len(expected_kernels)} kernels (FSR1 + Nearest/Bilinear/Area/Bicubic/Lanczos/NIS + flipY/copy)",
    )

    with tempfile.TemporaryDirectory() as td:
        td_p = pathlib.Path(td)
        metal_file = td_p / "fsr1.metal"
        metal_file.write_text(msl)
        r_metal = subprocess.run(
            [
                "xcrun", "-sdk", "iphoneos", "metal",
                "-std=metal3.0", "-Wall", "-Wextra", "-Werror",
                "-c", str(metal_file), "-o", str(td_p / "fsr1.air"),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        check(
            r_metal.returncode == 0,
            f"iOS Metal compiler compiles all scaling kernels cleanly (stderr={r_metal.stderr.strip()})",
        )

        sdk = subprocess.check_output(
            ["xcrun", "-sdk", "iphoneos", "--show-sdk-path"],
            env=env,
            text=True,
        ).strip()

        r_fsr = subprocess.run(
            [
                "xcrun", "-sdk", "iphoneos", "clang",
                "-arch", "arm64", "-isysroot", sdk, "-miphoneos-version-min=18.0",
                "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                "-c", str(fsr_m_path), "-o", str(td_p / "MadeiraFSR1.o"),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        check(
            r_fsr.returncode == 0,
            f"iOS clang compiles MadeiraFSR1.m under -Werror cleanly (stderr={r_fsr.stderr.strip()})",
        )

        r_gl = subprocess.run(
            [
                "xcrun", "-sdk", "iphoneos", "clang",
                "-arch", "arm64", "-isysroot", sdk, "-miphoneos-version-min=18.0",
                "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                "-c", str(gl_m_path), "-o", str(td_p / "WiniosGL.o"),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        check(
            r_gl.returncode == 0,
            f"iOS clang compiles WiniosGL.m cleanly (stderr={r_gl.stderr.strip()})",
        )

        r_winios = subprocess.run(
            [
                "xcrun", "-sdk", "iphoneos", "clang",
                "-arch", "arm64", "-isysroot", sdk, "-miphoneos-version-min=18.0",
                "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                "-I", str(ROOT / "app/Madeira"),
                "-I", str(ROOT / "app/Madeira/Winios"),
                "-c", str(winios_m_path), "-o", str(td_p / "Winios.o"),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        check(
            r_winios.returncode == 0,
            f"iOS clang compiles Winios.m cleanly (stderr={r_winios.stderr.strip()})",
        )
        # Compile all app presenter objects and merge them without loading or
        # rebuilding Wine/DXMT. A relocatable link catches duplicate symbols and
        # nm checks that the shared optional hooks resolve to real definitions.
        fg_path = ROOT / "app/Madeira/Winios/MadeiraFrameGen.m"
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64",
                        "-miphoneos-version-min=18.0", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                        "-c", str(fg_path), "-o", str(td_p / "MadeiraFrameGen.o")], env=env, check=True)
        subprocess.run(["xcrun", "-sdk", "iphoneos", "ld", "-r", "-arch", "arm64",
                        "-o", str(td_p / "presenters.o"),
                        *[str(td_p / f"{name}.o") for name in ("MadeiraFSR1", "MadeiraFrameGen", "WiniosGL", "Winios")]],
                       env=env, check=True, capture_output=True, text=True)
        symbols = subprocess.check_output(["xcrun", "nm", "-u", str(td_p / "presenters.o")], env=env, text=True)
        assert not re.search(r"_madeira_(?:fsr_|fg_)", symbols), symbols
        check(True, "all four iPhoneOS arm64 presenter objects link with no unresolved FSR/FrameGen hooks")

        # Functional test of C helpers + real Metal GPU compute execution across all 7 compute backends.
        harness = td_p / "size_test.m"
        harness.write_text(
            '#import "MadeiraFSR1.h"\n'
            "#import <Metal/Metal.h>\n"
            "#include <assert.h>\n"
            "#include <stdint.h>\n"
            "#include <stdio.h>\n"
            "#include <stdlib.h>\n"
            "\n"
            "@interface MadeiraFSR1Scaler : NSObject\n"
            "@property (nonatomic, readonly) NSInteger backend;\n"
            "- (void)encodeToCommandBuffer:(id<MTLCommandBuffer>)cb\n"
            "                 colorTexture:(id<MTLTexture>)color\n"
            "                outputTexture:(id<MTLTexture>)output\n"
            "                        fence:(id<MTLFence>)fence\n"
            "                        flipY:(BOOL)flipY;\n"
            "@end\n"
            "\n"
            "static void upload_4x4(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLTexture> dst, const uint8_t px[4][4]) {\n"
            "    uint8_t raw[4 * 4 * 4];\n"
            "    for (int y = 0; y < 4; y++) {\n"
            "        for (int x = 0; x < 4; x++) {\n"
            "            int idx = (y * 4 + x) * 4;\n"
            "            uint8_t v = px[y][x];\n"
            "            raw[idx + 0] = v; raw[idx + 1] = v; raw[idx + 2] = v; raw[idx + 3] = 255;\n"
            "        }\n"
            "    }\n"
            "    id<MTLBuffer> buf = [dev newBufferWithBytes:raw length:sizeof(raw) options:MTLResourceStorageModeShared];\n"
            "    id<MTLCommandBuffer> cb = [q commandBuffer];\n"
            "    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];\n"
            "    [blit copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:16 sourceBytesPerImage:64\n"
            "              sourceSize:MTLSizeMake(4, 4, 1) toTexture:dst destinationSlice:0 destinationLevel:0\n"
            "       destinationOrigin:MTLOriginMake(0, 0, 0)];\n"
            "    [blit endEncoding];\n"
            "    [cb commit];\n"
            "    [cb waitUntilCompleted];\n"
            "}\n"
            "\n"
            "static void run_scale_case(id<MTLDevice> dev, id<MTLCommandQueue> q, const char *backend,\n"
            "                           const uint8_t inPx[4][4], NSUInteger outW, NSUInteger outH, BOOL flipY,\n"
            "                           uint8_t *outBytes) {\n"
            "    setenv(\"MADEIRA_UPSCALE_BACKEND\", backend, 1);\n"
            "    setenv(\"MADEIRA_FSR_SHARPNESS\", \"0.80\", 1);\n"
            "    assert(madeira_fsr_supports_spatial_scaler(dev) == 1);\n"
            "    void *rawScaler = madeira_fsr_new_spatial_scaler(dev, MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm,\n"
            "                                                     4, 4, outW, outH);\n"
            "    assert(rawScaler != NULL);\n"
            "    MadeiraFSR1Scaler *scaler = CFBridgingRelease(rawScaler);\n"
            "\n"
            "    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm\n"
            "                                                                                  width:4 height:4 mipmapped:NO];\n"
            "    sd.storageMode = MTLStorageModePrivate;\n"
            "    sd.usage = MTLTextureUsageShaderRead;\n"
            "    id<MTLTexture> src = [dev newTextureWithDescriptor:sd];\n"
            "    upload_4x4(dev, q, src, inPx);\n"
            "\n"
            "    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm\n"
            "                                                                                  width:outW height:outH mipmapped:NO];\n"
            "    dd.storageMode = MTLStorageModePrivate;\n"
            "    dd.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;\n"
            "    id<MTLTexture> dst = [dev newTextureWithDescriptor:dd];\n"
            "\n"
            "    NSUInteger rowBytes = outW * 4;\n"
            "    id<MTLBuffer> readBuf = [dev newBufferWithLength:rowBytes * outH options:MTLResourceStorageModeShared];\n"
            "    id<MTLCommandBuffer> cb = [q commandBuffer];\n"
            "    [scaler encodeToCommandBuffer:cb colorTexture:src outputTexture:dst fence:nil flipY:flipY];\n"
            "    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];\n"
            "    [blit copyFromTexture:dst sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)\n"
            "               sourceSize:MTLSizeMake(outW, outH, 1) toBuffer:readBuf destinationOffset:0\n"
            "      destinationBytesPerRow:rowBytes destinationBytesPerImage:rowBytes * outH];\n"
            "    [blit endEncoding];\n"
            "    [cb commit];\n"
            "    [cb waitUntilCompleted];\n"
            "    assert(cb.status == MTLCommandBufferStatusCompleted);\n"
            "    memcpy(outBytes, readBuf.contents, rowBytes * outH);\n"
            "}\n"
            "\n"
            "int main(void) {\n"
            '    setenv("MADEIRA_UPSCALE_FACTOR", "1.5", 1);\n'
            "    int ow = 0, oh = 0;\n"
            "    assert(madeira_fsr_compute_output_size(1280, 720, &ow, &oh) == 1);\n"
            "    assert(ow == 1920 && oh == 1080);\n"
            "    assert(madeira_fsr_compute_output_size(800, 600, &ow, &oh) == 1);\n"
            "    assert(ow == 1200 && oh == 900);\n"
            "    assert(madeira_fsr_compute_output_size(64, 64, &ow, &oh) == 0);\n"
            "    assert(ow == 64 && oh == 64);\n"
            '    setenv("MADEIRA_UPSCALE_FACTOR", "2.0", 1);\n'
            "    assert(madeira_fsr_compute_output_size(2560, 1440, &ow, &oh) == 1);\n"
            "    assert(ow == 4096 && oh == 2880);\n"
            '    unsetenv("MADEIRA_UPSCALE_FACTOR");\n'
            "    assert(madeira_fsr_compute_output_size(1280, 720, &ow, &oh) == 0);\n"
            "    assert(ow == 1280 && oh == 720);\n"
            "\n"
            '    unsetenv("MADEIRA_UPSCALE_BACKEND");\n'
            "    assert(madeira_fsr_prefers_nearest_filter() == 0);\n"
            "    assert(madeira_fsr_explicit_filter_mode() == -1);\n"
            '    setenv("MADEIRA_UPSCALE_BACKEND", "bilinear", 1);\n'
            "    assert(madeira_fsr_prefers_nearest_filter() == 0);\n"
            "    assert(madeira_fsr_explicit_filter_mode() == 0);\n"
            '    setenv("MADEIRA_UPSCALE_BACKEND", "nearest", 1);\n'
            "    assert(madeira_fsr_prefers_nearest_filter() == 1);\n"
            "    assert(madeira_fsr_explicit_filter_mode() == 1);\n"
            "\n"
            "    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();\n"
            "    assert(dev != nil);\n"
            "    id<MTLCommandQueue> q = [dev newCommandQueue];\n"
            "    const uint8_t stepCol0[4][4] = {\n"
            "        {255, 0, 0, 0}, {255, 0, 0, 0}, {255, 0, 0, 0}, {255, 0, 0, 0}\n"
            "    };\n"
            "    const uint8_t stepVert[4][4] = {\n"
            "        {255, 255, 255, 255}, {255, 255, 255, 255}, {0, 0, 0, 0}, {0, 0, 0, 0}\n"
            "    };\n"
            "    uint8_t out6[6 * 6 * 4];\n"
            "    uint8_t out8[8 * 8 * 4];\n"
            "\n"
            "    /* Nearest 1.5x (4->6): pure crisp {0, 255}, col 0 white, cols 1..5 black */\n"
            '    run_scale_case(dev, q, "nearest", stepCol0, 6, 6, NO, out6);\n'
            "    for (int x = 0; x < 6; x++) {\n"
            "        uint8_t v = out6[x * 4];\n"
            "        assert(v == (x == 0 ? 255 : 0));\n"
            "    }\n"
            "\n"
            "    /* Area 1.5x (4->6): col 0=255, col 1 covers 50% col0 + 50% col1 -> 127..128, cols 2..5=0 */\n"
            '    run_scale_case(dev, q, "area", stepCol0, 6, 6, NO, out6);\n'
            "    assert(out6[0 * 4] == 255);\n"
            "    assert(out6[1 * 4] >= 126 && out6[1 * 4] <= 129);\n"
            "    assert(out6[2 * 4] == 0 && out6[5 * 4] == 0);\n"
            "\n"
            "    /* Area 2.0x (4->8): exact pixel box coverage -> [255, 255, 0, 0, ...] */\n"
            '    run_scale_case(dev, q, "area", stepCol0, 8, 8, NO, out8);\n'
            "    assert(out8[0 * 4] == 255 && out8[1 * 4] == 255 && out8[2 * 4] == 0 && out8[7 * 4] == 0);\n"
            "\n"
            "    /* Bilinear 2.0x (4->8): smooth step [255, ~191, ~64, 0, ...] */\n"
            '    run_scale_case(dev, q, "bilinear", stepCol0, 8, 8, NO, out8);\n'
            "    int bilinJump = (int)out8[1 * 4] - (int)out8[2 * 4];\n"
            "    assert(out8[0 * 4] == 255 && out8[1 * 4] > out8[2 * 4] && out8[2 * 4] > 0 && out8[3 * 4] == 0);\n"
            "\n"
            "    /* Bicubic, Lanczos, NIS, FSR1 (2.0x): valid alpha=255 and sharper step jump than bilinear */\n"
            '    const char *sharpBackends[] = { "bicubic", "lanczos", "nis", "fsr1" };\n'
            "    for (int i = 0; i < 4; i++) {\n"
            "        run_scale_case(dev, q, sharpBackends[i], stepCol0, 8, 8, NO, out8);\n"
            "        int jump = (int)out8[1 * 4] - (int)out8[2 * 4];\n"
            "        assert(out8[0 * 4] == 255 && out8[3 * 4] == 0 && out8[1 * 4 + 3] == 255);\n"
            "        assert(jump > bilinJump);\n"
            "    }\n"
            "\n"
            "    /* flipY:YES vertically mirrors bottom-up GL input across single-pass and FSR1 paths */\n"
            '    run_scale_case(dev, q, "area", stepVert, 8, 8, YES, out8);\n'
            "    assert(out8[0] == 0 && out8[(7 * 8) * 4] == 255);\n"
            '    run_scale_case(dev, q, "nis", stepVert, 8, 8, YES, out8);\n'
            "    assert(out8[0] == 0 && out8[(7 * 8) * 4] == 255);\n"
            "\n"
            "    /* MetalFX direct-out (Private), Shared colorTexture direct-in, *_sRGB->*_sRGB,\n"
            "       and RT-only *_sRGB -> non-sRGB view-matched blit under Metal validation */\n"
            "    {\n"
            '        setenv("MADEIRA_UPSCALE_BACKEND", "metalfx", 1);\n'
            "        const NSUInteger inW = 64, inH = 64, outW = 96, outH = 96;\n"
            "        uint8_t *inBuf = malloc(inW * inH * 4);\n"
            "        uint8_t *gotBuf = malloc(outW * outH * 4);\n"
            "        for (NSUInteger i = 0; i < inW * inH; i++) {\n"
            "            inBuf[i*4+0] = 64; inBuf[i*4+1] = 128; inBuf[i*4+2] = 192; inBuf[i*4+3] = 255;\n"
            "        }\n"
            "        /* 1) Shared colorTexture -> Shared outputTexture (BGRA8Unorm) */\n"
            "        MTLTextureDescriptor *sdSh = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:inW height:inH mipmapped:NO];\n"
            "        sdSh.storageMode = MTLStorageModeShared;\n"
            "        sdSh.usage = MTLTextureUsageShaderRead;\n"
            "        id<MTLTexture> srcSh = [dev newTextureWithDescriptor:sdSh];\n"
            "        [srcSh replaceRegion:MTLRegionMake2D(0, 0, inW, inH) mipmapLevel:0 withBytes:inBuf bytesPerRow:inW * 4];\n"
            "        MTLTextureDescriptor *ddSh = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:outW height:outH mipmapped:NO];\n"
            "        ddSh.storageMode = MTLStorageModeShared;\n"
            "        ddSh.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;\n"
            "        id<MTLTexture> dstSh = [dev newTextureWithDescriptor:ddSh];\n"
            "        id mfxCache = nil;\n"
            "        id<MTLCommandBuffer> cb = [q commandBuffer];\n"
            "        assert(madeira_fsr_encode_to_output(dev, cb, srcSh, dstSh, inW, inH, outW, outH, 0, nil, &mfxCache));\n"
            "        [cb commit]; [cb waitUntilCompleted];\n"
            "        assert(cb.status == MTLCommandBufferStatusCompleted);\n"
            "        [dstSh getBytes:gotBuf bytesPerRow:outW * 4 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];\n"
            "        assert(abs((int)gotBuf[(48*outW+48)*4+0] - 64) <= 2 && abs((int)gotBuf[(48*outW+48)*4+1] - 128) <= 2 && abs((int)gotBuf[(48*outW+48)*4+2] - 192) <= 2);\n"
            "        /* 2) Private -> Private directOut MetalFX */\n"
            "        MTLTextureDescriptor *ddPr = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:outW height:outH mipmapped:NO];\n"
            "        ddPr.storageMode = MTLStorageModePrivate;\n"
            "        ddPr.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;\n"
            "        id<MTLTexture> dstPr = [dev newTextureWithDescriptor:ddPr];\n"
            "        cb = [q commandBuffer];\n"
            "        assert(madeira_fsr_encode_to_output(dev, cb, srcSh, dstPr, inW, inH, outW, outH, 0, nil, &mfxCache));\n"
            "        id<MTLBlitCommandEncoder> rb = [cb blitCommandEncoder];\n"
            "        [rb copyFromTexture:dstPr toTexture:dstSh];\n"
            "        [rb endEncoding];\n"
            "        [cb commit]; [cb waitUntilCompleted];\n"
            "        assert(cb.status == MTLCommandBufferStatusCompleted);\n"
            "        [dstSh getBytes:gotBuf bytesPerRow:outW * 4 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];\n"
            "        assert(abs((int)gotBuf[(48*outW+48)*4+0] - 64) <= 2 && abs((int)gotBuf[(48*outW+48)*4+1] - 128) <= 2 && abs((int)gotBuf[(48*outW+48)*4+2] - 192) <= 2);\n"
            "        /* 3) BGRA8Unorm_sRGB -> BGRA8Unorm_sRGB Shared output (exact fxOut format) */\n"
            "        MTLTextureDescriptor *sdSrgb = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB width:inW height:inH mipmapped:NO];\n"
            "        sdSrgb.storageMode = MTLStorageModeShared;\n"
            "        sdSrgb.usage = MTLTextureUsageShaderRead;\n"
            "        id<MTLTexture> srcSrgb = [dev newTextureWithDescriptor:sdSrgb];\n"
            "        [srcSrgb replaceRegion:MTLRegionMake2D(0, 0, inW, inH) mipmapLevel:0 withBytes:inBuf bytesPerRow:inW * 4];\n"
            "        MTLTextureDescriptor *ddSrgb = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB width:outW height:outH mipmapped:NO];\n"
            "        ddSrgb.storageMode = MTLStorageModeShared;\n"
            "        ddSrgb.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;\n"
            "        id<MTLTexture> dstSrgb = [dev newTextureWithDescriptor:ddSrgb];\n"
            "        cb = [q commandBuffer];\n"
            "        assert(madeira_fsr_encode_to_output(dev, cb, srcSrgb, dstSrgb, inW, inH, outW, outH, 0, nil, &mfxCache));\n"
            "        [cb commit]; [cb waitUntilCompleted];\n"
            "        assert(cb.status == MTLCommandBufferStatusCompleted);\n"
            "        [dstSrgb getBytes:gotBuf bytesPerRow:outW * 4 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];\n"
            "        assert(abs((int)gotBuf[(48*outW+48)*4+0] - 64) <= 2 && abs((int)gotBuf[(48*outW+48)*4+1] - 128) <= 2 && abs((int)gotBuf[(48*outW+48)*4+2] - 192) <= 2);\n"
            "        /* 4) RT-only BGRA8Unorm_sRGB (no ShaderRead/PFV) -> BGRA8Unorm Shared via metalfx + fsr1 */\n"
            "        MTLTextureDescriptor *sdRt = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB width:inW height:inH mipmapped:NO];\n"
            "        sdRt.storageMode = MTLStorageModePrivate;\n"
            "        sdRt.usage = MTLTextureUsageRenderTarget;\n"
            "        id<MTLTexture> srcRt = [dev newTextureWithDescriptor:sdRt];\n"
            "        cb = [q commandBuffer];\n"
            "        id<MTLBlitCommandEncoder> up = [cb blitCommandEncoder];\n"
            "        [up copyFromTexture:srcSrgb toTexture:srcRt];\n"
            "        [up endEncoding];\n"
            "        assert(madeira_fsr_encode_to_output(dev, cb, srcRt, dstSh, inW, inH, outW, outH, 0, nil, &mfxCache));\n"
            "        [cb commit]; [cb waitUntilCompleted];\n"
            "        assert(cb.status == MTLCommandBufferStatusCompleted);\n"
            "        [dstSh getBytes:gotBuf bytesPerRow:outW * 4 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];\n"
            "        assert(abs((int)gotBuf[(48*outW+48)*4+0] - 64) <= 2 && abs((int)gotBuf[(48*outW+48)*4+1] - 128) <= 2 && abs((int)gotBuf[(48*outW+48)*4+2] - 192) <= 2);\n"
            '        setenv("MADEIRA_UPSCALE_BACKEND", "fsr1", 1);\n'
            "        cb = [q commandBuffer];\n"
            "        assert(madeira_fsr_encode_to_output(dev, cb, srcRt, dstSh, inW, inH, outW, outH, 0, nil, &mfxCache));\n"
            "        [cb commit]; [cb waitUntilCompleted];\n"
            "        assert(cb.status == MTLCommandBufferStatusCompleted);\n"
            "        [dstSh getBytes:gotBuf bytesPerRow:outW * 4 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];\n"
            "        assert(abs((int)gotBuf[(48*outW+48)*4+0] - 64) <= 2 && abs((int)gotBuf[(48*outW+48)*4+1] - 128) <= 2 && abs((int)gotBuf[(48*outW+48)*4+2] - 192) <= 2);\n"
            "        free(inBuf); free(gotBuf);\n"
            "    }\n"
            "    return 0;\n"
            "}\n"
        )
        r_host = subprocess.run(
            [
                "xcrun", "-sdk", "macosx", "clang",
                "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-I", str(fsr_h_path.parent),
                str(fsr_m_path), str(harness),
                "-framework", "Foundation", "-framework", "Metal",
                "-framework", "MetalFX", "-framework", "QuartzCore",
                *weak_hooks,
                "-o", str(td_p / "size_test"),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        if r_host.returncode == 0:
            dbg_env = dict(env, MTL_DEBUG_LAYER="1")
            r_run = subprocess.run([str(td_p / "size_test")], env=dbg_env, capture_output=True, text=True)
            check(
                r_run.returncode == 0,
                f"Metal GPU compute, MetalFX Shared/Private/sRGB & sizing checks pass with MTL_DEBUG_LAYER=1 (stderr={r_run.stderr.strip()})",
            )
        else:
            check(False, f"host size_test compile failed: {r_host.stderr.strip()}")
        subprocess.run(["xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                        str(fsr_m_path), str(ROOT / "tests/host/fsr1-deferred-gpu.m"),
                        "-framework", "Foundation", "-framework", "Metal", "-framework", "MetalFX",
                        "-framework", "QuartzCore", *weak_hooks, "-o", str(td_p / "deferred-gpu")], env=env, check=True)
        subprocess.run([str(td_p / "deferred-gpu")], env=dict(env, MTL_DEBUG_LAYER="1"), check=True)
        check(True, "deferred handoff + shared display scaler + flipY exact GPU pixels across all 9 backends")

    r_patch = subprocess.run(
        ["git", "-C", str(ROOT / "dxmt"), "apply", "--check", str(patch_path)],
        capture_output=True,
        text=True,
    )
    check(r_patch.returncode == 0, "0002-fsr1-upscaler-hooks.patch applies cleanly on clean dxmt submodule")

    r_dxmt_clean = subprocess.run(
        ["git", "-C", str(ROOT / "dxmt"), "status", "--porcelain"],
        capture_output=True,
        text=True,
    )
    check(r_dxmt_clean.returncode == 0 and not r_dxmt_clean.stdout.strip(), "dxmt submodule working tree is clean")

    expected_hooks = {
        "_madeira_fsr_supports_spatial_scaler",
        "_madeira_fsr_new_spatial_scaler",
        "_madeira_fsr_encode_spatial_scale",
        "_madeira_fsr_layer_set_props",
        "_madeira_fsr_layer_get_logical_size",
        "_madeira_fsr_wrap_next_drawable",
        "_madeira_fsr_unwrap_and_encode",
    }
    if dxmt_archive.exists():
        r_nm = subprocess.run(["nm", "-u", str(dxmt_archive)], capture_output=True, text=True)
        present_hooks = {line.strip() for line in r_nm.stdout.splitlines() if "madeira_fsr_" in line}
        check(
            expected_hooks <= present_hooks,
            f"libdxmt_combined.a references all 7 madeira_fsr_* hooks (missing: {sorted(expected_hooks - present_hooks)})",
        )
    else:
        check(False, "app/Madeira/libdxmt_combined.a exists")

    pbx = pbx_path.read_text()
    check(
        "Winios/MadeiraFSR1.m" in pbx and "Winios/MadeiraFSR1.m in Sources" in pbx and "Winios/MadeiraFSR1.h" in pbx,
        "MadeiraFSR1.m/.h registered in Madeira.xcodeproj",
    )

    gl_m = gl_m_path.read_text()
    winios_m = winios_m_path.read_text()
    winios_h = winios_h_path.read_text()
    check(
        'madeira_fsr_compute_output_size' in gl_m
        and 'madeira_fsr_encode_gl' in gl_m
        and 'madeira_fsr_prefers_nearest_filter' in gl_m,
        "WiniosGL.m invokes MadeiraFSR1 and nearest sampler filter on OpenGL / Zink presents",
    )
    check(
        'void winios_set_layer_filter(int mode);' in winios_h
        and 'void winios_set_layer_filter(int mode)' in winios_m,
        "Winios exposes and implements winios_set_layer_filter",
    )

    lib_swift = lib_swift_path.read_text()
    content_swift = content_swift_path.read_text()
    bridge_m = bridge_m_path.read_text()
    check(
        'MADEIRA_UPSCALE_BACKEND' in lib_swift
        and 'MADEIRA_FSR_SHARPNESS' in lib_swift
        and 'Picker("Upscaling method"' in lib_swift
        and 'Picker("Upscaling factor"' in lib_swift
        and 'LabeledContent("FSR sharpness")' in lib_swift
        and 'LabeledContent("NIS sharpness")' in lib_swift
        and 'Text("1× (Filter only)")' in lib_swift
        and all(t in lib_swift for t in ('"Bilinear"', '"Nearest"', '"Area"', '"Bicubic"', '"Lanczos"', '"NVIDIA NIS"'))
        and 'MADEIRA_UPSCALE_FACTOR' in content_swift
        and 'winios_set_layer_filter' in content_swift
        and 'madeira_fsr_reset_session();' in bridge_m
        and 'MADEIRA_UPSCALE_BACKEND' in bridge_m
        and 'MADEIRA_FSR_SHARPNESS' in bridge_m
        and 'MADEIRA_UPSCALE_FACTOR' in bridge_m,
        "Swift UI, layer filter wiring, ContentView env export, and WineProcessBridge cleanup are wired",
    )

    xc = json.loads(xcstrings_path.read_text())
    langs = {"de", "es", "ko", "pt-BR", "ru", "zh-Hans"}
    for key in (
        "Upscaling method",
        "Upscaling factor",
        "Integer",
        "Bilinear",
        "Nearest",
        "Area",
        "Bicubic",
        "Lanczos",
        "NVIDIA NIS",
        "1× (Filter only)",
        "MetalFX",
        "AMD FSR 1.0",
        "MetalFX + FSR Sharp",
        "FSR sharpness",
        "NIS sharpness",
        "Renders at the resolution above and scales or upscales it across Direct3D 9, 11, 12 and OpenGL (1× applies Bilinear or Nearest filter directly).",
    ):
        entry = xc["strings"].get(key, {})
        locs = set(entry.get("localizations", {}).keys())
        check(langs <= locs, f"Localizable.xcstrings translates {key!r} into all 6 languages")

    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
