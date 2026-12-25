#!/usr/bin/env python3
"""Repeat the Swift NativeGuest diagnostic in fresh host processes; no IPA or device."""

import argparse
import hashlib
import json
import math
import platform
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "integration" / "LinuxArm64"
SWIFT = ROOT / "app" / "Madeira" / "LinuxArm64Diagnostic.swift"


def build(tmp, seconds, core, source):
    clang_flags = ["-std=c11", "-Wall", "-Wextra", "-Werror", "-O2"]
    imports = "import Foundation\n"
    swift_flags = ["-swift-version", "5", "-import-objc-header", core / "NativeGuest.h"]
    if sys.platform == "win32":
        clang_flags.append("-fms-runtime-lib=dll")
        imports += ("import WinSDK\nfunc getpagesize() -> DWORD { var info = SYSTEM_INFO(); "
                    "GetSystemInfo(&info); return info.dwPageSize }\n")
    else:
        imports += "#if canImport(Darwin)\nimport Darwin\n#else\nimport Glibc\n#endif\n"
    objects = []
    for src in sorted(core.glob("*.c")):
        obj = tmp / (src.stem + ".o")
        subprocess.run(["clang", *clang_flags, "-c", src, "-o", obj], check=True, timeout=60)
        objects.append(obj)
    runner = source[source.index("private func runLinuxArm64Sample()"):source.rindex("#endif")]
    main = tmp / "main.swift"
    main.write_text(imports + runner + f"\nprint(runLinuxArm64Sample(seconds: {seconds}))\n",
                    encoding="utf-8")
    exe = tmp / ("runner.exe" if sys.platform == "win32" else "runner")
    subprocess.run(["swiftc", *swift_flags, main, *objects, "-o", exe], check=True,
                   timeout=120, stdout=sys.stderr)
    return exe


def measure(exe, seconds):
    out = subprocess.run([exe], check=True, timeout=seconds + 15, capture_output=True,
                         encoding="utf-8").stdout
    report, sep, payload = out.partition("\nNG_BASELINE_JSON ")
    if not sep or "NativeGuest ARM64 · PASS" not in report or "P3.5 IPC + mmap + futex ✓" not in report:
        raise RuntimeError(report)
    record = json.loads(payload)
    if record["platform"] != "host" or record["schema"] != 1 or len(record["launches"]) != 20:
        raise RuntimeError("Unexpected diagnostic platform, schema or launch count")
    if record["loadStatus"] != ("completed" if seconds else "skipped"):
        raise RuntimeError(record["loadStatus"])
    if not record["start"].get("bytes") or not record["end"].get("bytes"):
        raise RuntimeError("Host memory counters unavailable")
    if seconds:
        points = record["load"]
        if (len(points) < 2 or points[-1]["elapsedNS"] < seconds * 10**9 or
                any(p["steps"] >= q["steps"] or p["elapsedNS"] >= q["elapsedNS"]
                    for p, q in zip(points, points[1:]))):
            raise RuntimeError("Load did not make progress")
    return record


def summarize(records):
    durations = sorted(launch["loadNS"] + launch["runNS"] + launch["freeNS"]
                       for r in records for launch in r["launches"])
    rates = [r["load"][-1]["steps"] * 10**9 / r["load"][-1]["elapsedNS"]
             for r in records if r["load"]]
    return {
        "platform": records[0]["platform"],
        "processes": len(records),
        "launches": len(durations),
        "medianLaunchNS": statistics.median(durations),
        "phaseMedianNS": {key: statistics.median(l[key] for r in records for l in r["launches"])
                          for key in ("loadNS", "runNS", "freeNS")},
        "p95LaunchNS": durations[math.ceil(len(durations) * 0.95) - 1],
        "rangeLaunchNS": [durations[0], durations[-1]],
        "medianLoopStepsPerSecond": round(statistics.median(rates)) if rates else None,
        "memoryMetric": records[0]["memoryMetric"],
        "maxProcessPeakBytes": max(r["end"].get("processPeakBytes", 0) for r in records) or None,
        "thermalStates": sorted({state for r in records for state in
                                [r["thermalStart"], r["thermalEnd"], *(p["thermal"] for p in r["load"])]}),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=5, help="fresh host processes (1–50)")
    parser.add_argument("--seconds", type=int, default=1, help="CPU loop seconds per process (0–900)")
    parser.add_argument("--output", type=Path, help="new JSON file for raw metrics")
    options = parser.parse_args()
    if not 1 <= options.runs <= 50 or not 0 <= options.seconds <= 900:
        parser.error("out of range --runs or --seconds")
    if options.output and options.output.exists():
        parser.error("choose a new --output path")
    digest = hashlib.sha256()
    with tempfile.TemporaryDirectory(prefix="nativeguest-baseline-") as directory:
        tmp = Path(directory)
        core = tmp / "core"
        core.mkdir()
        for path in sorted([SWIFT, *(p for p in CORE.iterdir() if p.suffix in {".h", ".c", ".inc"})]):
            data = path.read_bytes()
            digest.update(path.name.encode() + b"\0" + hashlib.sha256(data).digest())
            (core / path.name).write_bytes(data)
        exe = build(tmp, options.seconds, core, (core / SWIFT.name).read_text(encoding="utf-8"))
        records = [measure(exe, options.seconds) for _ in range(options.runs)]
    result = {"sourceSHA256": digest.hexdigest(), "machine": platform.machine(),
              "summary": summarize(records), "records": records}
    if options.output:
        with options.output.open("x", encoding="utf-8") as output:
            json.dump(result, output, indent=2)
            output.write("\n")
    print(json.dumps(result["summary"], indent=2))


if __name__ == "__main__":
    main()
