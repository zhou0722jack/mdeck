"""Link the same offline store tests against system libcrypto and zlib on Linux."""
from pathlib import Path

fixtures = Path(__file__).resolve().parent / "fixtures"


def provider():
    return ['-import-objc-header', str(fixtures / 'StoreLinux.h'), '-lcrypto', '-lz',
            str(fixtures / 'StoreLinux.swift')]


def linux_source(text):
    return (text.replace("import CryptoKit", "").replace("import Compression", "")
            .replace("import Foundation\n", "import Foundation\nimport FoundationNetworking\n", 1))
