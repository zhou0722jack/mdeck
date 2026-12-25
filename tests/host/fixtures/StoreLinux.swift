// SPDX-License-Identifier: GPL-3.0-or-later
// Linux-only provider bindings for the host tests. Keep Apple builds on CryptoKit.
import Foundation
func autoreleasepool<T>(_ body: () throws -> T) rethrows -> T { try body() }

enum Insecure {
    struct SHA1 {
        private var context = SHA_CTX()
        init() { precondition(SHA1_Init(&context) == 1) }
        mutating func update(data: Data) {
            data.withUnsafeBytes { precondition(SHA1_Update(&context, $0.baseAddress, $0.count) == 1) }
        }
        mutating func finalize() -> Data {
            var bytes = [UInt8](repeating: 0, count: 20)
            precondition(SHA1_Final(&bytes, &context) == 1)
            return Data(bytes)
        }
        static func hash(data: Data) -> Data {
            var h = SHA1()
            h.update(data: data)
            return h.finalize()
        }
    }
}

struct SymmetricKey { let data: Data }
enum AES {
    enum GCM {
        struct Nonce { let data: Data; init(data: Data) throws { self.data = data } }
        struct SealedBox {
            let nonce: Nonce, ciphertext: Data, tag: Data
            init(nonce: Nonce, ciphertext: Data, tag: Data) throws {
                self.nonce = nonce
                self.ciphertext = ciphertext
                self.tag = tag
            }
        }
        static func open(_ box: SealedBox, using key: SymmetricKey) throws -> Data {
            let message = box.ciphertext, nonce = box.nonce.data, tag = box.tag
            var bytes = [UInt8](repeating: 0, count: message.count + 16)
            guard store_open(Array(key.data), Int32(key.data.count), Array(nonce), Int32(nonce.count),
                             Array(tag), Int32(tag.count), Array(message), Int32(message.count), &bytes) == 1
            else { throw CocoaError(.fileReadCorruptFile) }
            return Data(bytes.prefix(message.count))
        }
    }
}
