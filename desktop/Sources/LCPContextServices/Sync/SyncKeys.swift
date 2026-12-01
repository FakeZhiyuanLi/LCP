import CryptoKit
import Foundation

public enum SyncCryptoError: LocalizedError, Equatable {
    case invalidSalt
    case wrongKey
    case corruptWrap
    case corruptBlob
    case blobIDMismatch
    case probeFailed
    case keyDerivationFailed

    public var errorDescription: String? {
        switch self {
        case .invalidSalt: return "The server returned an invalid account salt."
        case .wrongKey: return "The password or recovery secret does not unlock this account's encryption key."
        case .corruptWrap: return "The account's stored encryption key is damaged."
        case .corruptBlob: return "A backup file could not be decrypted. It is damaged or belongs to another account or library."
        case .blobIDMismatch: return "A backup file does not match its identifier."
        case .probeFailed: return "LCP could not confirm the encryption key before saving it, so nothing was changed. Try again."
        case .keyDerivationFailed: return "LCP could not derive keys from the password on this Mac."
        }
    }
}

/// The master key comes from Argon2id(password, the account's 16-byte salt); HKDF-SHA256
/// splits it into the auth key (sent to the server) and the key-encryption key (kept on the Mac).
public struct SyncKeySchedule: @unchecked Sendable {
    public static let saltByteCount = 16
    public static let authInfo = Data("lcp-sync-auth-v1".utf8)
    public static let keyEncryptionInfo = Data("lcp-sync-kek-v1".utf8)

    public let authKey: Data
    public let keyEncryptionKey: SymmetricKey

    public init(masterKey: Data) {
        authKey = Self.hkdf(inputKeyMaterial: masterKey, salt: Data(), info: Self.authInfo, outputByteCount: 32)
        keyEncryptionKey = SymmetricKey(data: Self.hkdf(inputKeyMaterial: masterKey, salt: Data(),
                                                        info: Self.keyEncryptionInfo, outputByteCount: 32))
    }

    /// Passwords are compared in Unicode NFC so the same typed password gives the same key on every Mac.
    public static func derive(password: String, salt: Data, parameters: Argon2id.Parameters = .sync) throws -> SyncKeySchedule {
        guard salt.count == saltByteCount else { throw SyncCryptoError.invalidSalt }
        let normalized = Data(password.precomposedStringWithCanonicalMapping.utf8)
        do {
            let master = try Argon2id.hash(password: normalized, salt: salt, parameters: parameters)
            return SyncKeySchedule(masterKey: master)
        } catch { throw SyncCryptoError.keyDerivationFailed }
    }

    static func hkdf(inputKeyMaterial: Data, salt: Data, info: Data, outputByteCount: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: inputKeyMaterial), salt: salt,
                                         info: info, outputByteCount: outputByteCount)
        return key.withUnsafeBytes { Data($0) }
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "The system random number generator failed.")
        return Data(bytes)
    }

    /// 128 random bits as 32 lowercase hex characters (user, library IDs).
    static func randomHexID() -> String { randomBytes(16).map { String(format: "%02x", $0) }.joined() }
}

/// The account data key: 32 random bytes generated on the Mac at sign-up and never displayed.
public struct SyncDataKey: Equatable, @unchecked Sendable {
    public static let currentVersion: UInt32 = 1
    public let bytes: Data
    public let version: UInt32

    public init(bytes: Data, version: UInt32 = SyncDataKey.currentVersion) throws {
        guard bytes.count == 32 else { throw SyncCryptoError.corruptWrap }
        self.bytes = bytes; self.version = version
    }

    public static func generate() -> SyncDataKey {
        // swiftlint:disable:next force_try
        try! SyncDataKey(bytes: SyncKeySchedule.randomBytes(32))
    }

    var symmetricKey: SymmetricKey { SymmetricKey(data: bytes) }
}

public enum SyncWrapKind: String, Sendable {
    case password
    case recovery
}

/// A wrap is `ChaChaPoly.SealedBox.combined` (nonce || ciphertext || tag) of the data key,
/// with associated data binding the wrap version, its kind and the user ID.
public enum SyncKeyWrap {
    public static let version = "v1"

    public static func associatedData(kind: SyncWrapKind, userID: String) -> Data {
        Data(["lcp-sync-wrap", version, kind.rawValue, userID].joined(separator: "\u{0}").utf8)
    }

    public static func wrap(_ dataKey: SyncDataKey, with key: SymmetricKey, kind: SyncWrapKind, userID: String) throws -> Data {
        try ChaChaPoly.seal(dataKey.bytes, using: key, authenticating: associatedData(kind: kind, userID: userID)).combined
    }

    public static func unwrap(_ wrapped: Data, with key: SymmetricKey, kind: SyncWrapKind, userID: String) throws -> SyncDataKey {
        guard wrapped.count == 12 + 32 + 16, let box = try? ChaChaPoly.SealedBox(combined: wrapped) else {
            throw SyncCryptoError.corruptWrap
        }
        guard let bytes = try? ChaChaPoly.open(box, using: key, authenticating: associatedData(kind: kind, userID: userID)) else {
            throw SyncCryptoError.wrongKey
        }
        return try SyncDataKey(bytes: bytes)
    }
}

/// Before sign-up or a password change completes, a probe blob sealed with the original data
/// key must open with the key unwrapped from exactly what is about to be uploaded.
public enum SyncProbe {
    public static func verify(original: SyncDataKey, unwrapped: SyncDataKey, userID: String) throws {
        let context = SyncBlobContext(userID: userID, libraryID: String(repeating: "0", count: 32), keyVersion: original.version)
        let probe = SyncKeySchedule.randomBytes(32)
        guard let sealed = try? SyncBlobCipher.seal(probe, key: original, context: context, role: .probe),
              let opened = try? SyncBlobCipher.open(sealed.box, expectedID: sealed.id, key: unwrapped,
                                                    context: context, role: .probe),
              opened == probe else { throw SyncCryptoError.probeFailed }
    }
}

public enum SyncPasswordPolicy {
    public static let minimumLength = 12
    private static let common: Set<String> = [
        "password", "password1", "password12", "password123", "password1234", "passw0rd", "qwerty", "qwertyuiop",
        "qwerty123", "123456789012", "1234567890", "iloveyou", "letmein", "welcome", "welcome123", "admin",
        "administrator", "changeme", "trustno1", "football", "baseball", "dragon", "monkey", "sunshine",
        "princess", "superman", "abc123", "abcdefghijkl", "correcthorsebatterystaple", "lcpdesktop", "lcpsync",
    ]

    public struct Violation: LocalizedError, Equatable {
        public let errorDescription: String?
    }

    public static func validate(_ password: String) throws {
        guard password.count >= minimumLength else {
            throw Violation(errorDescription: "Use a password of at least \(minimumLength) characters.")
        }
        guard password.utf8.count <= 1_024 else { throw Violation(errorDescription: "The password is too long.") }
        let folded = password.lowercased().filter { $0.isLetter || $0.isNumber }
        let trimmed = folded.trimmingCharacters(in: .decimalDigits)
        if common.contains(folded) || common.contains(trimmed) || Set(folded).count <= 2 || isSequence(folded) {
            throw Violation(errorDescription: "This password is too common. Choose a less predictable password.")
        }
    }

    private static func isSequence(_ value: String) -> Bool {
        let scalars = value.unicodeScalars.map(\.value)
        guard scalars.count >= 6 else { return false }
        let steps = Set(zip(scalars, scalars.dropFirst()).map { Int($1) - Int($0) })
        return steps == [1] || steps == [-1]
    }
}

public enum SyncUsername {
    public struct Invalid: LocalizedError, Equatable {
        public var errorDescription: String? {
            "Usernames have 3 to 32 characters: lowercase letters, digits, dots, dashes and underscores, starting with a letter or digit."
        }
    }

    public static func normalize(_ value: String) throws -> String {
        let username = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard username.range(of: "^[a-z0-9][a-z0-9._-]{2,31}$", options: .regularExpression) != nil else { throw Invalid() }
        return username
    }
}
