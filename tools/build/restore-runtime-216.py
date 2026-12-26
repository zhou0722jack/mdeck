#!/usr/bin/env python3
"""Stage only runtime resources from the matching public build, never app code or signatures."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[2]
INPUTS = ["build", "tools/build", "wine", "dxmt", "FEX", "madeira-dock", "madeira-d3d12",
          "app/Madeira/d3d12", "app/Madeira/arm64ec-windows", "app/Madeira/aarch64-windows",
          "app/Madeira/i386-windows", "research/remote-metal"]
RECIPE = "46e2f14d8f42ed372a314fbbb0a8624c915316ef140b68d660d9c9391047ec40"
TREE = "9eda4078d5cb1426b756af65c7adb88fcdb0304b"
IPA = "3a33e1761ae46563d22908c17a85df3d0d2a49da686735ddbeb764abab84f972"
PREFIX = "Payload/Madeira.app/"


def restore(ipa, root):
    listing = subprocess.check_output(["git", "ls-tree", "-r", "HEAD", "--", *INPUTS], cwd=ROOT)
    recipes = b"".join(line for line in listing.splitlines(True) if not line.endswith(
        (b"\ttools/build/direct-runtime.py\n", b"\ttools/build/restore-runtime-216.py\n")))
    if hashlib.sha256(recipes).hexdigest() != RECIPE:
        raise SystemExit("Runtime inputs changed. Dispatch the full component build.")
    with ipa.open("rb") as src:
        digest = hashlib.sha256()
        for chunk in iter(lambda: src.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != IPA:
        raise SystemExit("Build 4 IPA checksum mismatch")

    target = root / ".direct-runtime"
    target.mkdir()
    with zipfile.ZipFile(ipa) as z:
        manifest = z.read(PREFIX + "runtime-build.json")
        source = json.loads(manifest)
        if source["tree"] != TREE or not source["build_only"] or source["graphics216"]:
            raise SystemExit("Unexpected component source")
        for name, part in source["components"].items():
            for path, sha in part["files"].items():
                data = z.read(PREFIX + path)
                if hashlib.sha256(data).hexdigest() != sha:
                    raise SystemExit(f"Component checksum mismatch: {path}")
                out = target / name / path
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(data)
            print(name, len(part["files"]))
        for directory, dest in [("i386-windows", target / "i386"),
                                ("x86_64-vcruntime", root / "app/Madeira")]:
            for item in z.infolist():
                if item.filename.startswith(PREFIX + directory + "/") and not item.is_dir():
                    out = dest / item.filename[len(PREFIX):]
                    out.parent.mkdir(parents=True, exist_ok=True)
                    out.write_bytes(z.read(item))
        (target / "source.json").write_bytes(manifest)
    subprocess.run([sys.executable, ROOT / "tools/build/vcruntime.py",
                    root / "app/Madeira/x86_64-vcruntime"], check=True)


if __name__ == "__main__":
    restore(Path(sys.argv[1]), ROOT)
