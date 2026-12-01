import CryptoKit
import Foundation

public enum SyncRecoverySecretError: LocalizedError, Equatable {
    case wrongLength
    case invalidCharacter
    case checksumMismatch

    public var errorDescription: String? {
        switch self {
        case .wrongLength: return "A recovery secret has 32 characters in 8 groups of 4."
        case .invalidCharacter: return "The recovery secret contains a character that is not used in recovery secrets. Check each group."
        case .checksumMismatch: return "The recovery secret has a typo. Check each group against your saved copy."
        }
    }
}

/// 128 random bits plus a 32-bit checksum, shown once as 8 groups of 4 Crockford base32
/// characters. A typo fails the checksum instead of silently producing another key.
public struct SyncRecoverySecret: Equatable, @unchecked Sendable {
    public static let secretByteCount = 16
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let checksumLabel = Data("lcp-sync-recovery-checksum-v1".utf8)
    private static let keyInfo = Data("lcp-sync-recovery-v1".utf8)

    public let bytes: Data

    init(bytes: Data) { self.bytes = bytes }

    public static func generate() -> SyncRecoverySecret {
        SyncRecoverySecret(bytes: SyncKeySchedule.randomBytes(secretByteCount))
    }

    /// Accepts any case, spaces or dashes, and the usual look-alikes (O for 0, I and L for 1).
    public init(parsing text: String) throws {
        var values: [UInt8] = []
        for character in text.uppercased() where !(character.isWhitespace || character == "-") {
            let mapped: Character = character == "O" ? "0" : (character == "I" || character == "L") ? "1" : character
            guard let value = Self.alphabet.firstIndex(of: mapped) else { throw SyncRecoverySecretError.invalidCharacter }
            values.append(UInt8(value))
        }
        guard values.count == 32 else { throw SyncRecoverySecretError.wrongLength }
        var bytes = [UInt8]()
        var buffer: UInt32 = 0, bits = 0
        for value in values {
            buffer = (buffer << 5) | UInt32(value); bits += 5
            if bits >= 8 { bits -= 8; bytes.append(UInt8((buffer >> UInt32(bits)) & 0xff)) }
        }
        let secret = Data(bytes.prefix(Self.secretByteCount))
        guard Data(bytes.suffix(4)) == Self.checksum(secret) else { throw SyncRecoverySecretError.checksumMismatch }
        self.bytes = secret
    }

    public var displayString: String {
        let data = [UInt8](bytes + Self.checksum(bytes))
        var characters: [Character] = []
        var buffer: UInt32 = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte); bits += 8
            while bits >= 5 { bits -= 5; characters.append(Self.alphabet[Int((buffer >> UInt32(bits)) & 31)]) }
        }
        return stride(from: 0, to: characters.count, by: 4).map { String(characters[$0..<$0 + 4]) }.joined(separator: "-")
    }

    var wrappingKey: SymmetricKey {
        SymmetricKey(data: SyncKeySchedule.hkdf(inputKeyMaterial: bytes, salt: Data(), info: Self.keyInfo, outputByteCount: 32))
    }

    private static func checksum(_ secret: Data) -> Data {
        Data(SHA256.hash(data: checksumLabel + secret).prefix(4))
    }
}
