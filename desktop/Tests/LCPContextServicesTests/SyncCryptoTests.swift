import CryptoKit
import Foundation
import XCTest
@testable import LCPContextServices

final class SyncCryptoTests: XCTestCase {
    private let fast = Argon2id.Parameters(iterations: 1, memoryKiB: 64, parallelism: 1, outputLength: 32)
    private let userID = "0123456789abcdef0123456789abcdef"
    private let otherUserID = "fedcba9876543210fedcba9876543210"
    private let libraryID = "11111111111111111111111111111111"

    func testPasswordWrapRoundTripsAndAWrongPasswordFails() throws {
        let salt = Data(repeating: 3, count: 16)
        let dataKey = SyncDataKey.generate()
        let keys = try SyncKeySchedule.derive(password: "fictional river lantern", salt: salt, parameters: fast)
        let wrapped = try SyncKeyWrap.wrap(dataKey, with: keys.keyEncryptionKey, kind: .password, userID: userID)
        XCTAssertEqual(wrapped.count, 12 + 32 + 16, "nonce || ciphertext || tag")
        XCTAssertEqual(try SyncKeyWrap.unwrap(wrapped, with: keys.keyEncryptionKey, kind: .password, userID: userID), dataKey)

        let wrong = try SyncKeySchedule.derive(password: "fictional river lanterns", salt: salt, parameters: fast)
        XCTAssertThrowsError(try SyncKeyWrap.unwrap(wrapped, with: wrong.keyEncryptionKey, kind: .password, userID: userID)) {
            XCTAssertEqual($0 as? SyncCryptoError, .wrongKey)
        }
    }

    func testCorruptedOrTruncatedWrapIsRejected() throws {
        let dataKey = SyncDataKey.generate()
        let kek = SymmetricKey(size: .bits256)
        var wrapped = try SyncKeyWrap.wrap(dataKey, with: kek, kind: .password, userID: userID)
        wrapped[20] ^= 0x01
        XCTAssertThrowsError(try SyncKeyWrap.unwrap(wrapped, with: kek, kind: .password, userID: userID)) {
            XCTAssertEqual($0 as? SyncCryptoError, .wrongKey)
        }
        XCTAssertThrowsError(try SyncKeyWrap.unwrap(Data(wrapped.prefix(40)), with: kek, kind: .password, userID: userID)) {
            XCTAssertEqual($0 as? SyncCryptoError, .corruptWrap)
        }
    }

    func testWrapAssociatedDataBindsTheUserAndKind() throws {
        let dataKey = SyncDataKey.generate()
        let kek = SymmetricKey(size: .bits256)
        let wrapped = try SyncKeyWrap.wrap(dataKey, with: kek, kind: .password, userID: userID)
        XCTAssertThrowsError(try SyncKeyWrap.unwrap(wrapped, with: kek, kind: .password, userID: otherUserID))
        XCTAssertThrowsError(try SyncKeyWrap.unwrap(wrapped, with: kek, kind: .recovery, userID: userID))
        XCTAssertEqual(SyncKeyWrap.associatedData(kind: .password, userID: userID),
                       Data("lcp-sync-wrap\u{0}v1\u{0}password\u{0}\(userID)".utf8))
    }

    func testRecoveryWrapUsesTheRecoverySecret() throws {
        let dataKey = SyncDataKey.generate()
        let secret = SyncRecoverySecret.generate()
        let wrapped = try SyncKeyWrap.wrap(dataKey, with: secret.wrappingKey, kind: .recovery, userID: userID)
        let reparsed = try SyncRecoverySecret(parsing: secret.displayString.lowercased())
        XCTAssertEqual(try SyncKeyWrap.unwrap(wrapped, with: reparsed.wrappingKey, kind: .recovery, userID: userID), dataKey)
        XCTAssertThrowsError(try SyncKeyWrap.unwrap(wrapped, with: SyncRecoverySecret.generate().wrappingKey, kind: .recovery, userID: userID))
    }

    func testRecoverySecretFormatAndChecksum() throws {
        let secret = SyncRecoverySecret.generate()
        XCTAssertGreaterThanOrEqual(secret.bytes.count * 8, 128)
        let groups = secret.displayString.split(separator: "-")
        XCTAssertEqual(groups.count, 8)
        XCTAssertTrue(groups.allSatisfy { $0.count == 4 })
        XCTAssertEqual(try SyncRecoverySecret(parsing: secret.displayString), secret)
        XCTAssertEqual(try SyncRecoverySecret(parsing: " " + secret.displayString.replacingOccurrences(of: "-", with: " ") + "\n"), secret)
        XCTAssertNotEqual(SyncRecoverySecret.generate(), secret)

        // A single changed character fails the checksum instead of producing a different key.
        var characters = Array(secret.displayString)
        let index = characters.firstIndex { $0 != "-" }!
        characters[index] = characters[index] == "A" ? "B" : "A"
        XCTAssertThrowsError(try SyncRecoverySecret(parsing: String(characters))) {
            XCTAssertEqual($0 as? SyncRecoverySecretError, .checksumMismatch)
        }
        XCTAssertThrowsError(try SyncRecoverySecret(parsing: String(secret.displayString.dropLast()))) {
            XCTAssertEqual($0 as? SyncRecoverySecretError, .wrongLength)
        }
        XCTAssertThrowsError(try SyncRecoverySecret(parsing: "!" + String(secret.displayString.dropFirst()))) {
            XCTAssertEqual($0 as? SyncRecoverySecretError, .invalidCharacter)
        }
        for error in [SyncRecoverySecretError.checksumMismatch, .wrongLength, .invalidCharacter] {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testBlobSealingBindsContextAndRoleAndIDIsTheBoxDigest() throws {
        let key = SyncDataKey.generate()
        let context = SyncBlobContext(userID: userID, libraryID: libraryID, keyVersion: 1)
        let payload = Data("{\"cues\":[]}".utf8)
        let digest = SHA256.hash(data: payload).hex
        let sealed = try SyncBlobCipher.seal(payload, key: key, context: context, role: .payload(sha256: digest))
        XCTAssertEqual(sealed.id, SHA256.hash(data: sealed.box).hex)
        XCTAssertEqual(sealed.id.count, 64)
        XCTAssertEqual(try SyncBlobCipher.open(sealed.box, expectedID: sealed.id, key: key, context: context,
                                               role: .payload(sha256: digest)), payload)

        let anotherLibrary = SyncBlobContext(userID: userID, libraryID: "22222222222222222222222222222222", keyVersion: 1)
        let anotherUser = SyncBlobContext(userID: otherUserID, libraryID: libraryID, keyVersion: 1)
        let anotherVersion = SyncBlobContext(userID: userID, libraryID: libraryID, keyVersion: 2)
        for mismatched in [anotherLibrary, anotherUser, anotherVersion] {
            XCTAssertThrowsError(try SyncBlobCipher.open(sealed.box, expectedID: sealed.id, key: key, context: mismatched,
                                                         role: .payload(sha256: digest))) {
                XCTAssertEqual($0 as? SyncCryptoError, .corruptBlob)
            }
        }
        XCTAssertThrowsError(try SyncBlobCipher.open(sealed.box, expectedID: sealed.id, key: key, context: context, role: .manifest))
        XCTAssertThrowsError(try SyncBlobCipher.open(sealed.box, expectedID: sealed.id, key: SyncDataKey.generate(),
                                                     context: context, role: .payload(sha256: digest)))
        // A box served under another blob ID is refused before decryption.
        let other = try SyncBlobCipher.seal(payload, key: key, context: context, role: .payload(sha256: digest))
        XCTAssertNotEqual(other.id, sealed.id, "a fresh nonce gives a fresh blob ID")
        XCTAssertThrowsError(try SyncBlobCipher.open(other.box, expectedID: sealed.id, key: key, context: context,
                                                     role: .payload(sha256: digest))) {
            XCTAssertEqual($0 as? SyncCryptoError, .blobIDMismatch)
        }
    }

    func testProbeCheckDetectsAnUnwrapThatIsNotTheDataKey() throws {
        let key = SyncDataKey.generate()
        XCTAssertNoThrow(try SyncProbe.verify(original: key, unwrapped: key, userID: userID))
        XCTAssertThrowsError(try SyncProbe.verify(original: key, unwrapped: SyncDataKey.generate(), userID: userID)) {
            XCTAssertEqual($0 as? SyncCryptoError, .probeFailed)
        }
    }

    func testPasswordPolicy() {
        XCTAssertThrowsError(try SyncPasswordPolicy.validate("short pass"))
        XCTAssertThrowsError(try SyncPasswordPolicy.validate("password1234"))
        XCTAssertThrowsError(try SyncPasswordPolicy.validate("aaaaaaaaaaaaaaaa"))
        XCTAssertNoThrow(try SyncPasswordPolicy.validate("fictional amber orchard 42"))
        XCTAssertEqual(try SyncUsername.normalize("  Fictional.Ada "), "fictional.ada")
        XCTAssertThrowsError(try SyncUsername.normalize("ab"))
        XCTAssertThrowsError(try SyncUsername.normalize("-starts-with-dash"))
    }
}

extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
