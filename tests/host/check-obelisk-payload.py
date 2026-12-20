#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise local payload controls without any private IPA, key or guest code."""
import hashlib
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[2]
TOOLS = ROOT / "tools/obelisk"
sys.path.insert(0, str(TOOLS))
import payload


class PayloadTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="obelisk fixture ")
        self.addCleanup(temp.cleanup)
        self.temp = Path(temp.name)

    def test_reject_unpinned_ipa(self):
        self.assertEqual(set(payload.IPA_VERSIONS.values()), {"215", "216"})
        source = self.temp / "Madeira 0.2.216 public-id.ipa"
        source.write_bytes(b"not a trusted IPA")
        target = self.temp / "target"
        with self.assertRaisesRegex(ValueError, "unmodified"):
            payload.prepare(source, target)
        self.assertFalse(target.exists())
        command = [sys.executable, TOOLS / "payload.py", "--ipa", source]
        result = subprocess.run(command, env=dict(os.environ, GITHUB_ACTIONS="true"),
                                text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("local only", result.stderr)

    def test_guest_lock(self):
        # Construct a synthetic tree with a known POSIX order, including
        # entries whose Windows sort order and string separators differ.
        source = self.temp / "test.zip"
        prefix = "Payload/Madeira.app/"
        files = ["Z/file", "Z.txt", "a/bin"] + [f"b/{i:03d}" for i in range(953)]
        with zipfile.ZipFile(source, "w") as archive:
            for name in files + ["runtime-id.txt"]:
                item = zipfile.ZipInfo(prefix + payload.GUEST + "/" + name)
                item.external_attr = (stat.S_IFREG | (0o755 if name == "a/bin" else 0o644)) << 16
                data = payload.RUNTIME_ID + "\n" if name == "runtime-id.txt" else name
                archive.writestr(item, data.encode())
            archive.writestr(prefix + "embedded.mobileprovision", b"excluded")
        digest = hashlib.sha256()
        for name in ["Z", "Z/file", "Z.txt", "a", "a/bin", "b"] + files[3:]:
            digest.update(name.encode() + b"\0")
            if name in files:
                digest.update(name.encode())
        target = self.temp / "target"
        with patch.multiple(payload, TREE_SHA=digest.hexdigest(),
                            EXECUTABLES_SHA=hashlib.sha256(b"a/bin").hexdigest()):
            payload.extract(source, target)
            self.assertEqual(list(target.iterdir()), [target / payload.GUEST])
            payload.verify_guest(target)
            path = target / payload.GUEST / "a/bin"
            if os.name != "nt":
                path.chmod(0o644)
                with self.assertRaisesRegex(ValueError, "executable set"):
                    payload.verify_guest(target)
                path.chmod(0o755)
            path.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "guest digest"):
                payload.verify_guest(target)
        with self.assertRaisesRegex(ValueError, "executable set"):
            payload.verify_executables(["a/bin"])

    @unittest.skipIf(os.name == "nt", "Xcode build phases require POSIX")
    def test_actions_cannot_embed_private_inputs(self):
        app = self.temp / "Madeira.app"
        app.mkdir()
        env = dict(os.environ, GITHUB_ACTIONS="true", CODESIGNING_FOLDER_PATH=str(app),
                   MADEIRA_OBELISK_PAYLOAD=str(self.temp / "missing"))
        for script in [TOOLS / "bundle-core.sh", ROOT / "tools/build/package-ipa.sh"]:
            result = subprocess.run(["bash", script], env=env, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("local only", result.stderr)

    @unittest.skipUnless(sys.platform == "darwin", "requires iPhoneOS SDK and codesign")
    def test_nested_device_signatures(self):
        app = self.temp / "Madeira.app"
        sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()

        def compile_fixture(directory, name, framework=False):
            directory.mkdir(parents=True)
            info = {"CFBundleExecutable": name, "CFBundleIdentifier": "org.example." + name,
                    "CFBundlePackageType": "FMWK" if framework else "APPL",
                    "CFBundleVersion": "1", "MinimumOSVersion": "18.0"}
            (directory / "Info.plist").write_bytes(plistlib.dumps(info))
            args = ["xcrun", "--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios18.0",
                    "-isysroot", sdk, "-x", "c", "-", "-o", str(directory / name)]
            if framework:
                args += ["-dynamiclib", "-install_name", f"@rpath/{name}.framework/{name}"]
            function = b"fixture" if framework else b"main"
            subprocess.run(args, input=b"int " + function + b"(void) { return 0; }\n", check=True)

        compile_fixture(app, "Madeira")
        for name in payload.FRAMEWORKS:
            compile_fixture(app / "Frameworks" / (name + ".framework"), name, framework=True)
        guest = app / payload.GUEST
        guest.mkdir()
        stamp = guest / "runtime-id.txt"
        stamp.write_bytes(b"synthetic")
        phase = ["bash", TOOLS / "sign-core.sh"]
        env = dict(os.environ, CODE_SIGNING_ALLOWED="NO", EXPANDED_CODE_SIGN_IDENTITY="unused")
        subprocess.run(phase + ["sign", app], env=env, check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", app], check=True)
        verify = phase + ["verify", app]
        subprocess.run(verify, check=True)
        plists = [app / "Frameworks" / (n + ".framework") / "Info.plist" for n in payload.FRAMEWORKS]
        for member in plists + [stamp]:
            original = member.read_bytes()
            member.write_bytes(original + b"changed")
            self.assertNotEqual(subprocess.run(verify, capture_output=True).returncode, 0, member)
            member.write_bytes(original)
        subprocess.run(verify, check=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
