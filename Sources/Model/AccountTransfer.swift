import CommonCrypto
import CryptoKit
import Foundation

/// The `.ringside` file: sign-ins moved from one computer to another, sealed
/// with a code that is shown once and kept nowhere.
///
/// The Windows app reads and writes the same bytes. `docs/account-transfer.md`
/// describes them and `account-transfer-v1-vectors.json` pins them; change all
/// three together, or bump `version`.
enum AccountTransfer {
    static let format = "ringside-accounts"
    static let version = 1
    static let fileExtension = "ringside"
    static let kdfName = "PBKDF2-HMAC-SHA256"
    static let cipherName = "AES-256-GCM"
    static let additionalData = Data("ringside-accounts/1".utf8)
    static let iterations = 600_000
    /// A file chooses its own count, so both ends are bounded: too few weakens
    /// it, too many hangs whoever opens it.
    static let iterationRange = 100_000...5_000_000
    static let maxFileBytes = 1_048_576
    static let saltBytes = 16
    static let nonceBytes = 12
    static let tagBytes = 16

    static let maxAccounts = 64
    /// In Unicode scalars, which every platform counts alike.
    static let maxLabelLength = 200
    static let maxAddressLength = 254
    static let maxSlugLength = 64
    static let maxCredentialBytes = 65_536

    struct Account: Equatable {
        var provider: String
        var label: String
        var slug: String
        /// A JSON document as text, in whatever shape the provider's tool keeps.
        var credentials: String
        /// A JSON object, or nil.
        var profile: Data?
    }

    enum Failure: Error, Equatable, LocalizedError {
        /// One answer for both, so the file cannot be used to test codes.
        case wrongCodeOrDamaged
        case unknownVersion
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .wrongCodeOrDamaged: return L10n.t("The code is wrong or the file is damaged.")
            case .unknownVersion:
                return L10n.t("This file uses a format this version of Ringside does not know. Update Ringside and try again.")
            case .tooLarge: return L10n.t("This file is too large to be an accounts file.")
            }
        }
    }

    // MARK: - Text

    static func truncated(_ text: String, to limit: Int) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
    }

    /// For names and addresses that are shown: no control characters, and none
    /// of the bidirectional marks that can reorder what is read. Joiners stay,
    /// so emoji survive.
    static func displayable(_ text: String, limit: Int) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x061C, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x2069, 0xFEFF: return false
            default: return scalar.properties.generalCategory != .control
            }
        }
        return truncated(String(String.UnicodeScalarView(kept)), to: limit)
    }

    // MARK: - Code

    /// 32 characters, none of 0 O 1 I: 100 bits over 20 of them.
    static let codeAlphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    static let codeLength = 20

    static func makeCode() -> String {
        // 256 divides by 32, so the mask leaves every character equally likely.
        String(randomBytes(codeLength).map { codeAlphabet[Int($0 & 31)] })
    }

    static func displayCode(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 5)
            .map { String(code.dropFirst($0).prefix(5)) }
            .joined(separator: "-")
    }

    static func normalizeCode(_ typed: String) -> String {
        String(typed.uppercased().filter { !$0.isWhitespace && $0 != "-" })
    }

    static func isCompleteCode(_ typed: String) -> Bool {
        let code = normalizeCode(typed)
        return code.count == codeLength && code.allSatisfy(codeAlphabet.contains)
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    // MARK: - Seal and open

    static func seal(_ accounts: [Account], code: String, created: Date = Date()) throws -> Data {
        let file = try encrypt(plaintext(accounts, created: created), code: code,
                               salt: Data(randomBytes(saltBytes)), nonce: Data(randomBytes(nonceBytes)))
        guard file.count <= maxFileBytes, accounts.count <= maxAccounts else { throw Failure.tooLarge }
        return file
    }

    static func open(_ file: Data, code: String) throws -> [Account] {
        try accounts(in: decrypt(file, code: code))
    }

    static func plaintext(_ accounts: [Account], created: Date) throws -> Data {
        let list: [[String: Any]] = try accounts.map { account in
            let profile: Any = try account.profile.map { try JSONSerialization.jsonObject(with: $0) } ?? NSNull()
            return ["provider": account.provider, "label": account.label, "slug": account.slug,
                    "credentials": account.credentials, "profile": profile]
        }
        return try json(["created": ISO8601DateFormatter().string(from: created), "accounts": list])
    }

    static func encrypt(_ plaintext: Data, code: String, salt: Data, nonce: Data,
                        iterations: Int = iterations) throws -> Data {
        let key = try deriveKey(code: code, salt: salt, iterations: iterations)
        let box = try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce(data: nonce),
                                   authenticating: additionalData)
        return try json([
            "format": format, "version": version,
            "kdf": ["name": kdfName, "iterations": iterations, "salt": salt.base64EncodedString()],
            "cipher": cipherName,
            "nonce": nonce.base64EncodedString(),
            "data": (box.ciphertext + box.tag).base64EncodedString()
        ])
    }

    /// Everything that can be refused without the code is refused before the
    /// key is derived.
    static func decrypt(_ file: Data, code: String) throws -> Data {
        guard file.count <= maxFileBytes else { throw Failure.tooLarge }
        guard let root = StrictJSON.object(file),
              root["format"] as? String == format,
              let declared = StrictJSON.integer(root["version"])
        else { throw Failure.wrongCodeOrDamaged }
        guard declared == version else { throw Failure.unknownVersion }

        guard let kdf = root["kdf"] as? [String: Any],
              kdf["name"] as? String == kdfName,
              let count = StrictJSON.integer(kdf["iterations"]), iterationRange.contains(count),
              let salt = base64(kdf["salt"]), salt.count == saltBytes,
              root["cipher"] as? String == cipherName,
              let nonce = base64(root["nonce"]), nonce.count == nonceBytes,
              let sealed = base64(root["data"]), sealed.count >= tagBytes,
              isCompleteCode(code)
        else { throw Failure.wrongCodeOrDamaged }

        do {
            let key = try deriveKey(code: code, salt: salt, iterations: count)
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                            ciphertext: sealed.dropLast(tagBytes),
                                            tag: sealed.suffix(tagBytes))
            return try AES.GCM.open(box, using: key, authenticating: additionalData)
        } catch {
            throw Failure.wrongCodeOrDamaged
        }
    }

    static func deriveKey(code: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        let password = Array(normalizeCode(code).utf8).map { Int8(bitPattern: $0) }
        var key = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { saltBytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                 password, password.count,
                                 saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                 UInt32(iterations),
                                 &key, key.count)
        }
        guard status == kCCSuccess else { throw Failure.wrongCodeOrDamaged }
        return SymmetricKey(data: key)
    }

    /// The shape only. Whether each account's contents can be used here is the
    /// importer's to judge, account by account.
    static func accounts(in plaintext: Data) throws -> [Account] {
        guard let root = StrictJSON.object(plaintext),
              let created = root["created"] as? String,
              StrictJSON.isTime(created, utcSeconds: true),
              let list = root["accounts"] as? [[String: Any]], list.count <= maxAccounts
        else { throw Failure.wrongCodeOrDamaged }
        return try list.map { entry in
            guard let provider = entry["provider"] as? String,
                  let label = entry["label"] as? String, label.unicodeScalars.count <= maxLabelLength,
                  let slug = entry["slug"] as? String,
                  let credentials = entry["credentials"] as? String,
                  credentials.utf8.count <= maxCredentialBytes,
                  let value = entry["profile"], value is NSNull || value is [String: Any]
            else { throw Failure.wrongCodeOrDamaged }
            var profile: Data?
            if let object = value as? [String: Any] {
                profile = try json(object)
                guard profile!.count <= maxCredentialBytes else { throw Failure.wrongCodeOrDamaged }
            }
            return Account(provider: provider, label: label, slug: slug,
                           credentials: credentials, profile: profile)
        }
    }

    static func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// Canonical and padded only: one spelling for one run of bytes.
    private static func base64(_ value: Any?) -> Data? {
        guard let text = value as? String, let data = Data(base64Encoded: text),
              data.base64EncodedString() == text else { return nil }
        return data
    }
}
