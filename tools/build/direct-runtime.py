#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compile and transfer universal runtime outputs for the manual build-only workflow."""
import argparse
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app/Madeira"
OUTPUT = ROOT / ".direct-runtime"
runtime = runpy.run_path(str(ROOT / "tools/build/runtime-components.py"))
components = runtime["CONTRACT"]


def compile_component(name):
    env = dict(os.environ, MADEIRA_BUILD_ONLY="1", ROOT=str(ROOT),
               JOBS=os.environ.get("JOBS", str(os.cpu_count() or 4)))

    def run(*args):
        subprocess.run(list(args), cwd=ROOT, env=env, check=True)

    if name == "windows":
        # A single checkout holds the Wine import libraries and DXMT link
        # support. Recipes are in dependency order in parts.json.
        run("bash", "build/windows-runtime/prepare.sh")
        parts = runpy.run_path(str(ROOT / "build/windows-runtime/parts.py"))
        env["PATH"] = str(ROOT / "toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin") + os.pathsep + env["PATH"]
        for part in parts["PARTS"].values():
            run("bash", part["recipe"])
        sdk = runtime["sdk_key"]()
        owners = {k: {"key": parts["input_key"](k, sdk), "files": {}} for k in parts["PARTS"]}
        for item in APP.rglob("*"):
            if not item.is_file():
                continue
            path = item.relative_to(APP).as_posix()
            owner = parts["owner"](path)
            if owner:
                owners[owner]["files"][path] = runtime["digest"](item.read_bytes())
        for key, record in owners.items():
            record["dependencies"] = {d: owners[d]["key"] for d in parts["PARTS"][key]["dependencies"]}
        (APP / "windows-runtime-parts.json").write_text(json.dumps(
            {"schema": 1, "sdk": sdk, "parts": owners}, sort_keys=True, indent=2) + "\n")
    elif name == "dock":
        run("bash", "tools/build/setup-llvm-mingw.sh")
        run("git", "submodule", "update", "--init", "madeira-dock")
        run("bash", "build/madeira-dock/build.sh")
    else:
        run("bash", "tools/build/build-runtime-component.sh", name)


def collect(name):
    # A hit in the normal cache is read-only. Fresh outputs always stay in
    # the independent direct-build namespace, including the first cold run.
    source = ROOT / ".runtime-cache" / name / "files"
    dest = OUTPUT / name
    if source.is_dir():
        shutil.copytree(source, dest)
        return
    compile_component(name)
    for item in APP.rglob("*"):
        path = item.relative_to(APP).as_posix()
        if item.is_file() and runtime["owns"](name, path):
            output = dest / path
            output.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(item, output)


def stage():
    for name in [*components, "i386"]:
        shutil.copytree(OUTPUT / name, APP, dirs_exist_ok=True)


def manifest(bundle):
    records = {}
    for name in components:
        files = {}
        for item in (OUTPUT / name).rglob("*"):
            if item.is_file():
                path = item.relative_to(OUTPUT / name).as_posix()
                files[path] = runtime["digest"]((bundle / path).read_bytes())
        records[name] = {"schema": 1, "key": runtime["input_key"](name, runtime["sdk_key"]()), "files": files}
    data = {"schema": 1, "tree": runtime["git"]("rev-parse", "HEAD^{tree}"), "components": records,
            "graphics216": {}, "build_only": True}
    if os.environ.get("MADEIRA_RUNTIME_INPUT") == "50584088401":
        base = json.loads((OUTPUT / "source.json").read_text())
        data["runtime_input"] = {"run": 50584088401, "tree": base["tree"]}
        for name, record in records.items():
            record["key"] = base["components"][name]["key"]
    (bundle / runtime["MANIFEST"]).write_text(json.dumps(data, sort_keys=True, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("collect").add_argument("component", choices=components)
    commands.add_parser("stage")
    commands.add_parser("manifest").add_argument("bundle", type=Path)
    args = parser.parse_args()
    if args.action == "collect":
        collect(args.component)
    elif args.action == "stage":
        stage()
    else:
        manifest(args.bundle)
