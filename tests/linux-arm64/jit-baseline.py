#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the same NG_P36 ELF with and without the host JIT in paired processes."""
import argparse
import hashlib
import json
import platform
from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
CORE = HERE.parents[1] / "integration/LinuxArm64"


def build(tmp):
    files = [p for p in CORE.iterdir() if p.suffix in {".h", ".inc", ".c"}]
    digest = hashlib.sha256()
    for src in sorted(files + [HERE / "jit-baseline.c", Path(__file__)]):
        data = src.read_bytes().replace(b"\r\n", b"\n")
        digest.update(src.name.encode() + b"\0" + hashlib.sha256(data).digest())
        (tmp / src.name).write_bytes(data)
    flags = ["-O2", "-std=c11", "-Wall", "-Wextra", "-Werror"]
    if sys.platform == "win32":
        flags += ["-fms-runtime-lib=dll", "-Wl,/nodefaultlib:libcmt"]
    libs = ["-lm"] if sys.platform == "linux" else []
    exe = tmp / ("bench.exe" if sys.platform == "win32" else "bench")
    compiler = subprocess.check_output(["clang", "--version"], text=True).splitlines()[0]
    subprocess.run(["clang", *flags, *sorted(tmp.glob("*.c")), *libs, "-o", exe],
                   cwd=tmp, check=True, timeout=120)
    return exe, {"compiler": compiler, "flags": flags, "sha256": digest.hexdigest()}


def measure(exe, mode):
    result = subprocess.run([exe, mode], capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise SystemExit(f"{mode} stopped with {result.returncode}: {result.stderr.strip()}")
    records = [json.loads(line) for line in result.stdout.splitlines()]
    if len(records) != 2:
        raise SystemExit("Expected first and repeat execution")
    first, repeat = records
    for sample in records:
        if not sample["peakBytes"] or not sample["elapsedTicks"]:
            raise SystemExit("Missing host memory or time sample")
        if sample["exit"] != 42 or bytes.fromhex(sample["stdoutHex"]) != b"p36 jit workload ok\n":
            raise SystemExit(f"{mode}: incorrect guest output")
        if sample["steps"] != 1_000_034:
            raise SystemExit(f"{mode}: unexpected NG_P36 step count {sample['steps']}")
        if mode == "jit":
            if not sample["instructions"] or sample["rejected"]:
                raise SystemExit("No native execution or rejected code. No JIT speedup reported.")
            if not 0 < sample["vector_instructions"] <= sample["instructions"] <= sample["steps"]:
                raise SystemExit("Invalid native instruction counters")
            counted = sum(sample[k] for k in
                          ("instructions", "memory_instructions", "branches", "syscalls", "fallback"))
            if counted != sample["steps"]:
                raise SystemExit(f"JIT step accounting diverged: {counted} != {sample['steps']}")
        elif any(sample[k] for k in ("compiled", "hits", "instructions", "rejected")):
            raise SystemExit("Interpreter run unexpectedly used the JIT")
        sample["elapsedNS"] = round(sample["elapsedTicks"] * 10**9 / sample["ticksPerSecond"])
        sample["stepsPerSecond"] = round(sample["steps"] * sample["ticksPerSecond"] /
                                         sample["elapsedTicks"])
    if mode == "jit" and (not first["compiled"] or not repeat["hits"]):
        raise SystemExit("No fresh compilation or no cache reuse")
    return {"first": first, "repeat": repeat}


def summarize(records):
    out = {}
    for phase in ("first", "repeat"):
        jit = [rec["jit"][phase] for rec in records]
        ref = [rec["interpreter"][phase] for rec in records]
        hits = sum(r["hits"] for r in jit)
        compiled = sum(r["compiled"] for r in jit)
        out[phase] = {
            "steps": jit[0]["steps"],
            "interpreterMedianNS": median(r["elapsedNS"] for r in ref),
            "jitMedianNS": median(r["elapsedNS"] for r in jit),
            "interpreterMedianStepsPerSecond": median(r["stepsPerSecond"] for r in ref),
            "jitMedianStepsPerSecond": median(r["stepsPerSecond"] for r in jit),
            "medianPairedSpeedup": median(a["elapsedNS"] / b["elapsedNS"] for a, b in zip(ref, jit)),
            "jitMedianCompiled": median(r["compiled"] for r in jit),
            "jitMedianHits": median(r["hits"] for r in jit),
            "jitHitFraction": hits / (hits + compiled),
            "jitNativeFraction": sum(r["instructions"] for r in jit) / sum(r["steps"] for r in jit),
            "jitMedianCounters": {
                key: median(r[key] for r in jit) for key in
                ("instructions", "vector_instructions", "memory_instructions",
                 "branches", "syscalls", "links", "fallback", "rejected")
            },
            "interpreterMaxProcessPeakBytes": max(r["peakBytes"] for r in ref),
            "jitMaxProcessPeakBytes": max(r["peakBytes"] for r in jit),
        }
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", default=5, type=int, help="independent interpreter/JIT pairs (1-50)")
    parser.add_argument("--output", type=Path, help="save complete samples to a new JSON file")
    args = parser.parse_args()
    if not 1 <= args.runs <= 50:
        parser.error("--runs must be between 1 and 50")
    if args.output and args.output.exists():
        parser.error("choose a new output file")
    records = []
    with tempfile.TemporaryDirectory(prefix="nativeguest-jit-") as directory:
        exe, build_info = build(Path(directory))
        for i in range(args.runs):
            # Alternate the order to reduce bias from other activity or thermal drift.
            order = ["interpreter", "jit"] if i % 2 == 0 else ["jit", "interpreter"]
            pair = {mode: measure(exe, mode) for mode in order}
            records.append(pair)
    report = {"system": platform.system(), "machine": platform.machine(), "build": build_info,
              "pairs": args.runs, "sample": "NG_P36", "slice": 16384,
              "peakMetric": "peak working set" if sys.platform == "win32" else "max RSS",
              "summary": summarize(records)}
    print(json.dumps(report, indent=2))
    if args.output:
        with args.output.open("x", encoding="utf-8") as f:
            json.dump({**report, "samples": records}, f, indent=2)
            f.write("\n")


if __name__ == "__main__":
    main()
