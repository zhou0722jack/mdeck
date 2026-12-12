#!/usr/bin/env python3
"""Exercise production Win64 installation. Never run any downloaded binary."""
from pathlib import Path
import argparse
import subprocess
import tempfile
import re

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / 'app/Madeira'
parser = argparse.ArgumentParser()
parser.add_argument('--official-packages', type=Path)
parser.add_argument('--download-official', action='store_true')
args = parser.parse_args()
source = (APP / 'SteamClient64Bootstrap.swift').read_text()
client = (APP / 'SteamClient.swift').read_text()
content = (APP / 'ContentView.swift').read_text()
assert 'SteamClient64Bootstrap.swift in Sources' in (ROOT / 'app/Madeira.xcodeproj/project.pbxproj').read_text()
assert 'prepareClient: { try await SteamClient.prepareSelectedClient(selectedArchitecture) }' in content
assert 'sessionsThisRun > 0' in content and 'MADEIRA_ONE_SESSION_PER_RUN' in content
assert 'SteamRuntimeRedirects()' in source and 'http.url == url' in source
pins = re.findall(r'Package\(file: "([^"]+)", bytes: (\d+), sha256: "([a-f0-9]{64})"\)', source)
assert len(pins) == 18 and sum(int(n) for _, n, _ in pins) == 361890302
if args.official_packages:
    manifest = (args.official_packages / 'manifest').read_text()
    assert pins == re.findall(r'(?m)^\t\t"file"\s+"([^"]+)"\s+"size"\s+"(\d+)"\s+"sha2"\s+"(\w+)"', manifest)
    subprocess.run(['python3', str(Path(__file__).with_name('steam-win64-index.py')), args.official_packages], check=True)
with tempfile.TemporaryDirectory(prefix='mdeck-client64-') as temporary:
    folder = Path(temporary)
    binary = folder / 'check'
    subprocess.run(['xcrun', 'swiftc', '-O', '-parse-as-library',
                    *[APP / (name + '.swift') for name in ('SteamClient64Bootstrap', 'SteamCEFPoolPatch',
                                                          'SteamRuntime', 'Localization', 'SteamKeyValues')],
                    ROOT / 'tests/host/fixtures/SteamClient64Check.swift', '-o', binary], check=True)
    command = [binary, folder, APP / 'BundledInstallers']
    if args.official_packages:
        command.append(args.official_packages.resolve())
    if args.download_official:
        command.append('--download-official')
    subprocess.run(command, check=True)
