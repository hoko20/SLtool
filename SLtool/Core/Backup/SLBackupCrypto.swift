import Foundation
import CryptoKit
import CommonCrypto
import Security

/// 账号凭证备份的密码加密层：AES-256-GCM + PBKDF2-HMAC-SHA256。
/// 明文备份保持原样（向后兼容）；加密备份是一个带 schema 的 JSON 信封。
/// 只依赖系统 CryptoKit / CommonCrypto，不引入第三方库。
enum SLBackupCrypto {
    static let schema = "app.sltool.encrypted-backup"
    static let kdf = "pbkdf2-hmac-sha256"
    static let cipher = "aes-256-gcm"
    static let defaultIterations = 210_000
    private static let minIterations = 10_000
    private static let maxIterations = 2_000_000
    private static let maxImportBytes = 5 * 1024 * 1024
    private static let associatedData = Data("app.sltool.encrypted-backup.v1".utf8)

    enum Failure: LocalizedError {
        case emptyPassword
        case encryptionFailed
        case wrongPassword
        case invalidFormat
        case unsupported
        case fileTooLarge

        var errorDescription: String? {
            switch self {
            case .emptyPassword: return "请输入备份密码"
            case .encryptionFailed: return "加密备份失败"
            case .wrongPassword: return "密码错误，或备份文件已损坏"
            case .invalidFormat: return "这不是有效的加密备份文件"
            case .unsupported: return "备份格式不受支持"
            case .fileTooLarge: return "备份文件过大"
            }
        }
    }

    private struct Envelope: Codable {
        var schema: String
        var format: Int
        var kdf: String
        var iterations: Int
        var cipher: String
        var salt: String
        var payload: String
    }

    /// 判断数据是否是本 App 的加密信封。用于导入时分叉：先尝试加密，否则当明文。
    static func isEncrypted(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (obj["schema"] as? String) == schema
    }

    /// 检测任意加密备份信封（含其它 App 的格式），用于给出「需要密码」的友好提示。
    static func looksEncrypted(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return obj["cipher"] != nil || obj["payload"] != nil || obj["sealedBox"] != nil
    }

    static func encrypt(_ plaintext: Data, password: String) throws -> Data {
        guard !password.isEmpty else { throw Failure.emptyPassword }
        var salt = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else {
            throw Failure.encryptionFailed
        }
        let saltData = Data(salt)
        let key = try deriveKey(password: password, salt: saltData, iterations: defaultIterations)
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: associatedData)
        guard let combined = box.combined else { throw Failure.encryptionFailed }
        let envelope = Envelope(schema: schema, format: 1, kdf: kdf,
                                iterations: defaultIterations, cipher: cipher,
                                salt: saltData.base64EncodedString(),
                                payload: combined.base64EncodedString())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(envelope)
    }

    static func decrypt(_ envelopeData: Data, password: String) throws -> Data {
        guard envelopeData.count <= maxImportBytes else { throw Failure.fileTooLarge }
        guard !password.isEmpty else { throw Failure.emptyPassword }
        let envelope: Envelope
        do { envelope = try JSONDecoder().decode(Envelope.self, from: envelopeData) }
        catch { throw Failure.invalidFormat }
        guard envelope.schema == schema, envelope.format == 1,
              envelope.kdf == kdf, envelope.cipher == cipher,
              (minIterations...maxIterations).contains(envelope.iterations),
              let salt = Data(base64Encoded: envelope.salt), salt.count >= 16,
              let combined = Data(base64Encoded: envelope.payload) else {
            throw Failure.invalidFormat
        }
        let key = try deriveKey(password: password, salt: salt, iterations: envelope.iterations)
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: associatedData)
        } catch {
            throw Failure.wrongPassword
        }
    }

    private static func deriveKey(password: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        let pass = Data(password.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        defer { derived.resetBytes(in: 0..<derived.count) }
        let status = pass.withUnsafeBytes { passRaw in
            salt.withUnsafeBytes { saltRaw in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passRaw.bindMemory(to: Int8.self).baseAddress, pass.count,
                    saltRaw.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations), &derived, derived.count)
            }
        }
        guard status == kCCSuccess else { throw Failure.encryptionFailed }
        return SymmetricKey(data: derived)
    }
}
