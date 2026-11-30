import Foundation
import CryptoKit
import Darwin

@main
struct UpdateSigningCLI {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count >= 2 else { throw CocoaError(.fileReadInvalidFileName) }
        switch args[1] {
        case "generate" where args.count == 4:
            let privateURL = URL(fileURLWithPath: args[2])
            let publicURL = URL(fileURLWithPath: args[3])
            guard !FileManager.default.fileExists(atPath: privateURL.path),
                  !FileManager.default.fileExists(atPath: publicURL.path) else { throw CocoaError(.fileWriteFileExists) }
            umask(0o077)
            let key = Curve25519.Signing.PrivateKey()
            try Data(key.rawRepresentation.base64EncodedString().utf8).write(to: privateURL, options: .withoutOverwriting)
            try Data((key.publicKey.rawRepresentation.base64EncodedString() + "\n").utf8).write(to: publicURL, options: .withoutOverwriting)
            print("更新密钥已生成。私钥不得提交到仓库。")
        case "sign" where args.count == 5:
            let archive = URL(fileURLWithPath: args[2])
            let expected = try UpdateSignature.readKey(at: URL(fileURLWithPath: args[3]))
            guard let text = ProcessInfo.processInfo.environment["LIGHTMONITOR_UPDATE_PRIVATE_KEY"],
                  let raw = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw CocoaError(.fileReadNoPermission)
            }
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
            guard key.publicKey.rawRepresentation == expected else { throw CocoaError(.fileReadCorruptFile) }
            let signature = try key.signature(for: UpdateSignature.payload(for: archive))
            try signature.write(to: URL(fileURLWithPath: args[4]), options: .atomic)
            guard try UpdateSignature.verify(archive: archive, signature: signature, publicKey: expected) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        case "self-test" where args.count == 2:
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try Data("test archive".utf8).write(to: file)
            let key = Curve25519.Signing.PrivateKey()
            let signature = try key.signature(for: UpdateSignature.payload(for: file))
            guard try UpdateSignature.verify(archive: file, signature: signature, publicKey: key.publicKey.rawRepresentation),
                  try !UpdateSignature.verify(archive: file, signature: signature, publicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try Data("modified archive".utf8).write(to: file)
            guard try !UpdateSignature.verify(archive: file, signature: signature, publicKey: key.publicKey.rawRepresentation) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            print("更新签名测试通过：有效签名、错误公钥及篡改文件。")
        default:
            print("Usage: generate <private-key-path> <public-key-path> | sign <archive> <public-key-path> <signature-path> | self-test")
            throw CocoaError(.fileReadInvalidFileName)
        }
    }
}
