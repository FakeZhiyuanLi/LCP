import CryptoKit
import Foundation
import XCTest
@testable import LCPContextServices

final class SyncArgon2Tests: XCTestCase {
    /// RFC 9106 section 5.3 (Argon2id, version 0x13): 32 KiB, 3 passes, 4 lanes,
    /// with a secret and associated data. Also the reference repository's kats/argon2id tag.
    func testRFC9106Argon2idVector() throws {
        let parameters = Argon2id.Parameters(iterations: 3, memoryKiB: 32, parallelism: 4, outputLength: 32)
        let tag = try Argon2id.hash(password: Data(repeating: 0x01, count: 32), salt: Data(repeating: 0x02, count: 16),
                                    parameters: parameters, secret: Data(repeating: 0x03, count: 8),
                                    associatedData: Data(repeating: 0x04, count: 12))
        XCTAssertEqual(tag.hex, "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659")
    }

    /// The Argon2id cases from src/test.c in phc-winner-argon2 tag 20190702 (version 0x13).
    func testReferenceRepositoryArgon2idVectors() throws {
        let cases: [(UInt32, UInt32, UInt32, String, String, String)] = [
            (2, 16, 1, "password", "somesalt", "09316115d5cf24ed5a15a31a3ba326e5cf32edc24702987c02b6566f61913cf7"),
            (2, 8, 1, "password", "somesalt", "9dfeb910e80bad0311fee20f9c0e2b12c17987b4cac90c2ef54d5b3021c68bfe"),
            (2, 8, 2, "password", "somesalt", "6d093c501fd5999645e0ea3bf620d7b8be7fd2db59c20d9fff9539da2bf57037"),
            (1, 16, 1, "password", "somesalt", "f6a5adc1ba723dddef9b5ac1d464e180fcd9dffc9d1cbf76cca2fed795d9ca98"),
            (4, 16, 1, "password", "somesalt", "9025d48e68ef7395cca9079da4c4ec3affb3c8911fe4f86d1a2520856f63172c"),
            (2, 16, 1, "differentpassword", "somesalt", "0b84d652cf6b0c4beaef0dfe278ba6a80df6696281d7e0d2891b817d8c458fde"),
            (2, 16, 1, "password", "diffsalt", "bdf32b05ccc42eb15d58fd19b1f856b113da1e9a5874fdcc544308565aa8141c"),
        ]
        for (iterations, memoryLog2, lanes, password, salt, expected) in cases {
            let parameters = Argon2id.Parameters(iterations: iterations, memoryKiB: 1 << memoryLog2, parallelism: lanes, outputLength: 32)
            let output = try Argon2id.hash(password: Data(password.utf8), salt: Data(salt.utf8), parameters: parameters)
            XCTAssertEqual(output.hex, expected, "t=\(iterations) m=2^\(memoryLog2) p=\(lanes) \(password)/\(salt)")
        }
    }

    func testSyncParametersMatchTheDesign() {
        XCTAssertEqual(Argon2id.Parameters.sync, Argon2id.Parameters(iterations: 3, memoryKiB: 65_536, parallelism: 1, outputLength: 32))
    }

    func testRejectsInvalidInput() {
        XCTAssertThrowsError(try Argon2id.hash(password: Data("pw".utf8), salt: Data("short".utf8),
                                               parameters: .init(iterations: 1, memoryKiB: 8, parallelism: 1, outputLength: 32)))
        XCTAssertThrowsError(try Argon2id.hash(password: Data("pw".utf8), salt: Data(repeating: 1, count: 16),
                                               parameters: .init(iterations: 0, memoryKiB: 8, parallelism: 1, outputLength: 32)))
    }

    /// RFC 5869 test cases 1 and 3 for the HKDF-SHA256 step of the key schedule.
    func testHKDFVectors() {
        let one = SyncKeySchedule.hkdf(inputKeyMaterial: Data(repeating: 0x0b, count: 22),
                                       salt: Data(hex: "000102030405060708090a0b0c"),
                                       info: Data(hex: "f0f1f2f3f4f5f6f7f8f9"), outputByteCount: 42)
        XCTAssertEqual(one.hex, "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
        let three = SyncKeySchedule.hkdf(inputKeyMaterial: Data(repeating: 0x0b, count: 22), salt: Data(), info: Data(), outputByteCount: 42)
        XCTAssertEqual(three.hex, "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")
    }

    func testKeyScheduleSplitsTheMasterKeyWithTheDesignLabels() throws {
        let master = Data((0..<32).map { UInt8($0) })
        let keys = SyncKeySchedule(masterKey: master)
        XCTAssertEqual(keys.authKey, SyncKeySchedule.hkdf(inputKeyMaterial: master, salt: Data(), info: Data("lcp-sync-auth-v1".utf8), outputByteCount: 32))
        XCTAssertEqual(keys.keyEncryptionKey.withUnsafeBytes { Data($0) },
                       SyncKeySchedule.hkdf(inputKeyMaterial: master, salt: Data(), info: Data("lcp-sync-kek-v1".utf8), outputByteCount: 32))
        XCTAssertEqual(keys.authKey.count, 32)
        XCTAssertNotEqual(keys.authKey, keys.keyEncryptionKey.withUnsafeBytes { Data($0) })
    }

    func testPasswordDerivationUsesArgon2idWithTheAccountSalt() throws {
        let parameters = Argon2id.Parameters(iterations: 1, memoryKiB: 64, parallelism: 1, outputLength: 32)
        let salt = Data(repeating: 7, count: 16)
        let keys = try SyncKeySchedule.derive(password: "fictional correct horse", salt: salt, parameters: parameters)
        let master = try Argon2id.hash(password: Data("fictional correct horse".utf8), salt: salt, parameters: parameters)
        XCTAssertEqual(keys.authKey, SyncKeySchedule(masterKey: master).authKey)
        XCTAssertThrowsError(try SyncKeySchedule.derive(password: "fictional correct horse", salt: Data(repeating: 7, count: 15), parameters: parameters))
    }
}

extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
