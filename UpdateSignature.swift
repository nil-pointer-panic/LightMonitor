import Foundation
import CryptoKit

enum UpdateSignature {
    static let maxArchiveBytes = 64 * 1024 * 1024

    static func readKey(at url: URL) throws -> Data {
        let text = try String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let key = Data(base64Encoded: text), key.count == 32 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return key
    }

    static func payload(for archive: URL) throws -> Data {
        let size = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= maxArchiveBytes else { throw CocoaError(.fileReadCorruptFile) }
        let bytes = try Data(contentsOf: archive, options: .mappedIfSafe)
        var payload = Data("LightMonitor update v1\n".utf8)
        payload.append(contentsOf: SHA256.hash(data: bytes))
        return payload
    }

    static func verify(archive: URL, signature: Data, publicKey: Data) throws -> Bool {
        guard signature.count == 64 else { return false }
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        return key.isValidSignature(signature, for: try payload(for: archive))
    }
}
