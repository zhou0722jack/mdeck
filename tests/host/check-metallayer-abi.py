#!/usr/bin/env python3
"""Verify ARM64 Objective-C ABI safety for CAMetalLayer private setter invocations.

Background:
Calling `NSObject.perform(_:with:)` with an `NSNumber` passes the `NSNumber *`
object pointer in ARM64 register x2 instead of a C BOOL / scalar. On ARM64,
`setNominalFramesPerSecond:` receives a 64-bit pointer address (e.g.
0x102d98010) instead of 120, and `setDisplaySyncEnabled:` relies on undefined
pointer-bit behavior.

This test:
1. Audits `app/Madeira/` to ensure no `.perform(_:with: NSNumber)` calls remain
   and that ContentView.swift + FPSOverlay.swift use `MetalLayerPrivateAPI`.
2. Extracts the exact `enum MetalLayerPrivateAPI` implementation from
   `app/Madeira/ContentView.swift`, compiles it together with real ARM64
   Objective-C probe classes, and runs it to prove:
   - `setDisplaySyncEnabled:(BOOL)` receives exact 0 / 1 (and NOT a pointer)
     and `displaySyncEnabled` reads back the exact confirmed boolean.
   - `setNominalFramesPerSecond:(NSInteger)` receives exact 120 (contrasted
     against `perform(_:with:)` which passes a pointer address != 120).
   - Alternate scalar encodings (`int`, `double` in d0, `float` in s0,
     `NSNumber *`) dispatch cleanly via `method_getArgumentType`, while
     unsupported struct encodings or missing selectors safely return `false`.
   - Real macOS `CAMetalLayer` toggles and confirms `displaySyncEnabled`.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CONTENT_PATH = ROOT / "app/Madeira/ContentView.swift"
OVERLAY_PATH = ROOT / "app/Madeira/FPSOverlay.swift"

failures = []


def check(cond, msg):
    print(("PASS: " if cond else "FAIL: ") + msg)
    if not cond:
        failures.append(msg)


def extract_block(source: str, header: str) -> str:
    start = source.index(header)
    brace = source.index("{", start)
    end, depth = brace + 1, 1
    while depth:
        ch = source[end]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        end += 1
    return source[start:end]


content_src = CONTENT_PATH.read_text(encoding="utf-8")
overlay_src = OVERLAY_PATH.read_text(encoding="utf-8")

# 1. Codebase audit: no broken NSObject.perform(_:with: NSNumber) calls remain.
bad_performs = []
for swift_file in sorted((ROOT / "app/Madeira").rglob("*.swift")):
    text = swift_file.read_text(encoding="utf-8")
    for lineno, line in enumerate(text.splitlines(), 1):
        code = line.split("//", 1)[0]
        if ".perform(" in code:
            bad_performs.append(f"{swift_file.relative_to(ROOT)}:{lineno}: {line.strip()}")

check(not bad_performs, f"no NSObject .perform( calls remain in app/Madeira (found: {bad_performs})")
check("enum MetalLayerPrivateAPI {" in content_src, "ContentView.swift defines MetalLayerPrivateAPI")
check("MetalLayerPrivateAPI.setDisplaySyncEnabled(metalLayer, false)" in content_src,
      "ContentView.swift calls MetalLayerPrivateAPI.setDisplaySyncEnabled")
check("MetalLayerPrivateAPI.displaySyncEnabled(metalLayer)" in content_src,
      "ContentView.swift reads back confirmed displaySyncEnabled state")
check("MetalLayerPrivateAPI.setNominalFramesPerSecond(metalLayer, hz)" in content_src,
      "ContentView.swift calls MetalLayerPrivateAPI.setNominalFramesPerSecond")
check("MetalLayerPrivateAPI.setDisplaySyncEnabled(layer, on)" in overlay_src
      and "MetalLayerPrivateAPI.displaySyncEnabled(layer)" in overlay_src,
      "FPSOverlay.swift reuses MetalLayerPrivateAPI and reads back confirmed displaySyncEnabled")

# 2. Extract the exact production helper and compile with real ARM64 Obj-C probes.
helper_src = extract_block(content_src, "enum MetalLayerPrivateAPI {")

probe_h = r'''
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <stdint.h>

@interface ProbeMetalLayer : NSObject
@property (nonatomic, readonly) NSInteger displaySyncCallCount;
@property (nonatomic, readonly) BOOL lastDisplaySync;
@property (nonatomic, readonly) NSInteger nominalFPSCallCount;
@property (nonatomic, readonly) NSInteger lastNominalFPS;
- (void)setDisplaySyncEnabled:(BOOL)enabled;
- (BOOL)displaySyncEnabled;
- (void)setNominalFramesPerSecond:(NSInteger)fps;
- (NSInteger)nominalFramesPerSecond;
@end

// Installs a raw uint64_t C IMP under type encoding "v@:B" so we can inspect
// the raw register value passed to setDisplaySyncEnabled: (0/1 vs pointer).
@interface ProbeRawBoolLayer : NSObject
@property (nonatomic, readonly) NSInteger callCount;
@property (nonatomic, readonly) uint64_t lastRawArg;
@property (nonatomic, readonly) BOOL storedValue;
@end

@interface ProbeInt32FPSLayer : NSObject
@property (nonatomic, readonly) int lastFPS;
@property (nonatomic, readonly) NSInteger callCount;
- (void)setNominalFramesPerSecond:(int)fps;
- (int)nominalFramesPerSecond;
@end

@interface ProbeDoubleFPSLayer : NSObject
@property (nonatomic, readonly) double lastFPS;
@property (nonatomic, readonly) NSInteger callCount;
- (void)setNominalFramesPerSecond:(double)fps;
- (double)nominalFramesPerSecond;
@end

@interface ProbeFloatFPSLayer : NSObject
@property (nonatomic, readonly) float lastFPS;
@property (nonatomic, readonly) NSInteger callCount;
- (void)setNominalFramesPerSecond:(float)fps;
- (float)nominalFramesPerSecond;
@end

@interface ProbeNumberFPSLayer : NSObject
@property (nonatomic, readonly) NSNumber *lastFPS;
@property (nonatomic, readonly) NSInteger callCount;
- (void)setNominalFramesPerSecond:(NSNumber *)fps;
@end

@interface ProbeUnsupportedStructLayer : NSObject
@property (nonatomic, readonly) NSInteger callCount;
- (void)setNominalFramesPerSecond:(CGRect)rect;
- (void)setDisplaySyncEnabled:(CGRect)rect;
@end
'''

probe_m = r'''
#import "probe.h"
#import <objc/runtime.h>

@implementation ProbeMetalLayer {
    BOOL _sync;
    NSInteger _fps;
}
- (instancetype)init {
    if ((self = [super init])) {
        _sync = YES;
        _fps = 60;
    }
    return self;
}
- (void)setDisplaySyncEnabled:(BOOL)enabled {
    _displaySyncCallCount += 1;
    _lastDisplaySync = enabled;
    _sync = enabled;
}
- (BOOL)displaySyncEnabled {
    return _sync;
}
- (void)setNominalFramesPerSecond:(NSInteger)fps {
    _nominalFPSCallCount += 1;
    _lastNominalFPS = fps;
    _fps = fps;
}
- (NSInteger)nominalFramesPerSecond {
    return _fps;
}
@end

@implementation ProbeRawBoolLayer {
    NSInteger _callCount;
    uint64_t _lastRawArg;
    BOOL _storedValue;
}
@synthesize callCount = _callCount;
@synthesize lastRawArg = _lastRawArg;
@synthesize storedValue = _storedValue;

static void rawSetDisplaySync(id selfObj, SEL _cmd, uint64_t rawX2) {
    (void)_cmd;
    ProbeRawBoolLayer *layer = (ProbeRawBoolLayer *)selfObj;
    layer->_callCount += 1;
    layer->_lastRawArg = rawX2;
    layer->_storedValue = (rawX2 & 0xff) != 0;
}

static BOOL rawGetDisplaySync(id selfObj, SEL _cmd) {
    (void)_cmd;
    return ((ProbeRawBoolLayer *)selfObj)->_storedValue;
}

+ (void)initialize {
    if (self == [ProbeRawBoolLayer class]) {
        class_addMethod(self, NSSelectorFromString(@"setDisplaySyncEnabled:"), (IMP)rawSetDisplaySync, "v@:B");
        class_addMethod(self, NSSelectorFromString(@"displaySyncEnabled"), (IMP)rawGetDisplaySync, "B@:");
    }
}
- (instancetype)init {
    if ((self = [super init])) {
        _storedValue = YES;
    }
    return self;
}
@end

@implementation ProbeInt32FPSLayer
- (void)setNominalFramesPerSecond:(int)fps {
    _callCount += 1;
    _lastFPS = fps;
}
- (int)nominalFramesPerSecond { return _lastFPS; }
@end

@implementation ProbeDoubleFPSLayer
- (void)setNominalFramesPerSecond:(double)fps {
    _callCount += 1;
    _lastFPS = fps;
}
- (double)nominalFramesPerSecond { return _lastFPS; }
@end

@implementation ProbeFloatFPSLayer
- (void)setNominalFramesPerSecond:(float)fps {
    _callCount += 1;
    _lastFPS = fps;
}
- (float)nominalFramesPerSecond { return _lastFPS; }
@end

@implementation ProbeNumberFPSLayer
- (void)setNominalFramesPerSecond:(NSNumber *)fps {
    _callCount += 1;
    _lastFPS = fps;
}
@end

@implementation ProbeUnsupportedStructLayer
- (void)setNominalFramesPerSecond:(CGRect)rect {
    (void)rect;
    _callCount += 1;
}
- (void)setDisplaySyncEnabled:(CGRect)rect {
    (void)rect;
    _callCount += 1;
}
@end
'''

swift_main = f'''
import Foundation
import ObjectiveC
import QuartzCore

{helper_src}

var failed = 0
func expect(_ cond: Bool, _ what: String) {{
    print((cond ? "PASS: " : "FAIL: ") + what)
    if !cond {{ failed += 1 }}
}}

// 1. Primary ARM64 probe: BOOL + NSInteger setters and getters.
let probe = ProbeMetalLayer()
expect(MetalLayerPrivateAPI.displaySyncEnabled(probe) == true,
       "ProbeMetalLayer initial displaySyncEnabled reads true")
expect(MetalLayerPrivateAPI.setDisplaySyncEnabled(probe, false),
       "setDisplaySyncEnabled(false) succeeds on ProbeMetalLayer")
expect(probe.displaySyncCallCount == 1 && !probe.lastDisplaySync
       && MetalLayerPrivateAPI.displaySyncEnabled(probe) == false,
       "setDisplaySyncEnabled(false) delivers exact BOOL 0 and reads back false")
expect(MetalLayerPrivateAPI.setDisplaySyncEnabled(probe, true),
       "setDisplaySyncEnabled(true) succeeds on ProbeMetalLayer")
expect(probe.displaySyncCallCount == 2 && probe.lastDisplaySync
       && MetalLayerPrivateAPI.displaySyncEnabled(probe) == true,
       "setDisplaySyncEnabled(true) delivers exact BOOL 1 and reads back true")

expect(MetalLayerPrivateAPI.setNominalFramesPerSecond(probe, 120),
       "setNominalFramesPerSecond(120) succeeds on ProbeMetalLayer")
expect(probe.nominalFPSCallCount == 1 && probe.lastNominalFPS == 120
       && MetalLayerPrivateAPI.nominalFramesPerSecond(probe) == 120,
       "setNominalFramesPerSecond(120) delivers exact NSInteger 120 (got \\(probe.lastNominalFPS))")

// Demonstrate the bug that perform(_:with: NSNumber) had on ARM64: it passes a pointer, not 120.
let legacyProbe = ProbeMetalLayer()
_ = legacyProbe.perform(NSSelectorFromString("setNominalFramesPerSecond:"), with: 120 as NSNumber)
expect(legacyProbe.lastNominalFPS != 120,
       "sanity check: legacy perform(_:with: NSNumber) corrupts NSInteger on ARM64 (received 0x\\(String(UInt(bitPattern: legacyProbe.lastNominalFPS), radix: 16)))")

// 2. Raw x2 register-level probe for BOOL setter (0/1, NOT an NSNumber pointer).
let rawBool = ProbeRawBoolLayer()
expect(MetalLayerPrivateAPI.setDisplaySyncEnabled(rawBool, false),
       "raw BOOL probe accepts setDisplaySyncEnabled(false)")
expect(rawBool.callCount == 1 && (rawBool.lastRawArg & 0xff) == 0 && (rawBool.lastRawArg >> 8) == 0
       && MetalLayerPrivateAPI.displaySyncEnabled(rawBool) == false,
       "raw BOOL probe received exact 0 in register x2 (raw=0x\\(String(rawBool.lastRawArg, radix: 16)))")
expect(MetalLayerPrivateAPI.setDisplaySyncEnabled(rawBool, true),
       "raw BOOL probe accepts setDisplaySyncEnabled(true)")
expect(rawBool.callCount == 2 && (rawBool.lastRawArg & 0xff) == 1 && (rawBool.lastRawArg >> 8) == 0
       && MetalLayerPrivateAPI.displaySyncEnabled(rawBool) == true,
       "raw BOOL probe received exact 1 in register x2 (raw=0x\\(String(rawBool.lastRawArg, radix: 16)))")

// 3. Alternate Obj-C argument encodings (int, double in d0, float in s0, NSNumber *).
let int32Probe = ProbeInt32FPSLayer()
expect(MetalLayerPrivateAPI.setNominalFramesPerSecond(int32Probe, 120)
       && int32Probe.callCount == 1 && int32Probe.lastFPS == 120
       && MetalLayerPrivateAPI.nominalFramesPerSecond(int32Probe) == 120,
       "int32 encoding (i) delivers exact 120")

let doubleProbe = ProbeDoubleFPSLayer()
expect(MetalLayerPrivateAPI.setNominalFramesPerSecond(doubleProbe, 120)
       && doubleProbe.callCount == 1 && doubleProbe.lastFPS == 120.0
       && MetalLayerPrivateAPI.nominalFramesPerSecond(doubleProbe) == 120,
       "double encoding (d, ARM64 d0) delivers exact 120.0")

let floatProbe = ProbeFloatFPSLayer()
expect(MetalLayerPrivateAPI.setNominalFramesPerSecond(floatProbe, 120)
       && floatProbe.callCount == 1 && floatProbe.lastFPS == 120.0
       && MetalLayerPrivateAPI.nominalFramesPerSecond(floatProbe) == 120,
       "float encoding (f, ARM64 s0) delivers exact 120.0")

let numberProbe = ProbeNumberFPSLayer()
expect(MetalLayerPrivateAPI.setNominalFramesPerSecond(numberProbe, 120)
       && numberProbe.callCount == 1 && numberProbe.lastFPS?.intValue == 120,
       "NSNumber object encoding (@) delivers NSNumber(120)")

// 4. Unsupported encodings and absent selectors fail safely without invoking IMP.
let badStruct = ProbeUnsupportedStructLayer()
expect(!MetalLayerPrivateAPI.setNominalFramesPerSecond(badStruct, 120)
       && !MetalLayerPrivateAPI.setDisplaySyncEnabled(badStruct, false)
       && badStruct.callCount == 0,
       "unsupported CGRect encoding is safely rejected without calling IMP")

let plain = NSObject()
expect(!MetalLayerPrivateAPI.setDisplaySyncEnabled(plain, false)
       && MetalLayerPrivateAPI.displaySyncEnabled(plain) == nil
       && !MetalLayerPrivateAPI.setNominalFramesPerSecond(plain, 120)
       && MetalLayerPrivateAPI.nominalFramesPerSecond(plain) == nil,
       "object without selectors returns false/nil safely")

// 5. Real macOS QuartzCore CAMetalLayer verification.
let metalLayer = CAMetalLayer()
expect(MetalLayerPrivateAPI.setDisplaySyncEnabled(metalLayer, false)
       && MetalLayerPrivateAPI.displaySyncEnabled(metalLayer) == false
       && metalLayer.displaySyncEnabled == false,
       "real CAMetalLayer disables displaySyncEnabled and confirms false")
expect(MetalLayerPrivateAPI.setDisplaySyncEnabled(metalLayer, true)
       && MetalLayerPrivateAPI.displaySyncEnabled(metalLayer) == true
       && metalLayer.displaySyncEnabled == true,
       "real CAMetalLayer enables displaySyncEnabled and confirms true")

exit(failed == 0 ? 0 : 1)
'''

with tempfile.TemporaryDirectory(prefix="mdeck-metallayer-abi-") as tmp:
    d = Path(tmp)
    (d / "probe.h").write_text(probe_h, encoding="utf-8")
    (d / "probe.m").write_text(probe_m, encoding="utf-8")
    (d / "main.swift").write_text(swift_main, encoding="utf-8")

    subprocess.run(
        ["xcrun", "clang", "-c", "-fobjc-arc", "-fmodules", str(d / "probe.m"), "-o", str(d / "probe.o")],
        check=True,
    )
    subprocess.run(
        [
            "xcrun", "swiftc",
            "-import-objc-header", str(d / "probe.h"),
            str(d / "main.swift"),
            str(d / "probe.o"),
            "-framework", "Foundation",
            "-framework", "QuartzCore",
            "-o", str(d / "check"),
        ],
        check=True,
    )
    res = subprocess.run([str(d / "check")])
    check(res.returncode == 0, "ARM64 Swift+ObjC MetalLayerPrivateAPI probe binary passed")

    # Optional iOS SDK typecheck of the extracted helper when Xcode iOS SDK is available.
    ios_env = os.environ.copy()
    sdk = None
    for dev_dir in [None, "/Applications/Xcode.app/Contents/Developer", "/Applications/Xcode-beta.app/Contents/Developer"]:
        env_try = ios_env.copy()
        if dev_dir:
            if not Path(dev_dir).exists():
                continue
            env_try["DEVELOPER_DIR"] = dev_dir
        probe_sdk = subprocess.run(
            ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"],
            env=env_try, capture_output=True, text=True,
        )
        if probe_sdk.returncode == 0 and probe_sdk.stdout.strip():
            sdk = probe_sdk.stdout.strip()
            ios_env = env_try
            break
    if sdk:
        ios_file = d / "ios_helper.swift"
        ios_file.write_text("import Foundation\nimport ObjectiveC\n\n" + helper_src + "\n", encoding="utf-8")
        tc = subprocess.run(
            ["xcrun", "swiftc", "-typecheck", "-sdk", sdk, "-target", "arm64-apple-ios18.0", str(ios_file)],
            env=ios_env,
        )
        check(tc.returncode == 0, "MetalLayerPrivateAPI typechecks cleanly against arm64-apple-ios18.0 SDK")
    else:
        print("SKIP: iphoneos SDK not installed; skipped arm64-apple-ios18.0 typecheck")

sys.exit(0 if not failures else 1)
