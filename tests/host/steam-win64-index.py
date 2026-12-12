"""Build the signed-app file index from the reviewed Valve Win64 ZIPs."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import zipfile

root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser()
parser.add_argument('archives', type=Path, help='Contains manifest and the 18 normal ZIP files')
parser.add_argument('--create', action='store_true')
args = parser.parse_args()
manifest = (args.archives / 'manifest').read_bytes()
assert hashlib.sha256(manifest).hexdigest() == 'd5aa8724a30324cc3247bce8c6a983264926fbd34858f71f554a9a9e96570b0f'
packages = re.findall(r'(?m)^\t\t"file"\s+"([^"]+)"\s+"size"\s+"(\d+)"\s+"sha2"\s+"(\w+)"', manifest.decode())
assert len(packages) == 18 and sum(int(n) for _, n, _ in packages) == 361890302
bundle = root / 'app/Madeira/BundledInstallers'
patches = {'bin/cef/cef.win64/' + item['name']: item for item in json.loads((bundle / 'SteamCEF4GiB.json').read_bytes())['patches']}
files = {}
for i, (name, size, sha) in enumerate(packages):
    path = args.archives / name
    assert path.stat().st_size == int(size) and hashlib.sha256(path.read_bytes()).hexdigest() == sha
    with zipfile.ZipFile(path) as archive:
        for item in archive.infolist():
            if item.is_dir():
                continue
            key = item.filename.replace('\\', '/').lower()
            digest = hashlib.sha256(archive.read(item)).hexdigest()
            if key in files:
                assert key == 'resource/sourceinit.dat' and files[key][1] == digest
                continue
            if key in patches:
                assert digest == patches[key]['sourceSHA256']
                digest = patches[key]['outputSHA256']
            files[key] = (i, digest)
assert len(files) == 6630 and patches.keys() <= files.keys()
index = ''.join(f'{i}\t{digest}\t{key}\n' for key, (i, digest) in sorted(files.items()))
target = bundle / 'SteamWin64.tsv'
if args.create:
    assert not target.exists()
    subprocess.run(['apply_patch'], input='*** Begin Patch\n*** Add File: ' + str(target) + '\n' +
                   ''.join('+' + line for line in index.splitlines(True)) + '*** End Patch\n', text=True, check=True)
assert target.read_bytes() == index.encode()
print('PASS 1794536281 18 archives, SHA256, CRC, 6630 file pins including patched CEF:', hashlib.sha256(index.encode()).hexdigest())
