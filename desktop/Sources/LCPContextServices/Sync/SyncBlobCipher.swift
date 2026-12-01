import CryptoKit
import Foundation

public struct SyncBlobContext: Equatable, Sendable {
    public let userID: String
    public let libraryID: String
    public let keyVersion: UInt32

    public init(userID: String, libraryID: String, keyVersion: UInt32) {
        self.userID = userID; self.libraryID = libraryID; self.keyVersion = keyVersion
    }
}

/// What a blob holds. A payload blob is bound to the plaintext digest the manifest names.
public enum SyncBlobRole: Equatable, Sendable {
    case manifest
    case payload(sha256: String)
    case probe

    var label: String {
        switch self {
        case .manifest: return "manifest"
        case .payload(let digest): return "payload:" + digest
        case .probe: return "probe"
        }
    }
}

public struct SealedSyncBlob: Equatable, Sendable {
    public let id: String
    public let box: Data
}

/// Blobs are `ChaChaPoly.SealedBox.combined` with a fresh random nonce; `blob_id` is the SHA-256
/// of that combined box. The associated data binds the user ID, library ID, data-key version and
/// the blob's role. The blob ID itself cannot be inside the associated data (it is a digest of the
/// sealed output), so `open` checks the box against its expected ID before decrypting.
public enum SyncBlobCipher {
    public static func associatedData(context: SyncBlobContext, role: SyncBlobRole) -> Data {
        Data(["lcp-sync-blob", "v1", context.userID, context.libraryID, "k\(context.keyVersion)", role.label]
            .joined(separator: "\u{0}").utf8)
    }

    public static func seal(_ plaintext: Data, key: SyncDataKey, context: SyncBlobContext, role: SyncBlobRole) throws -> SealedSyncBlob {
        let box = try ChaChaPoly.seal(plaintext, using: key.symmetricKey,
                                      authenticating: associatedData(context: context, role: role)).combined
        return SealedSyncBlob(id: blobID(of: box), box: box)
    }

    public static func open(_ box: Data, expectedID: String, key: SyncDataKey, context: SyncBlobContext,
                            role: SyncBlobRole) throws -> Data {
        guard blobID(of: box) == expectedID else { throw SyncCryptoError.blobIDMismatch }
        guard key.version == context.keyVersion, let sealed = try? ChaChaPoly.SealedBox(combined: box),
              let plaintext = try? ChaChaPoly.open(sealed, using: key.symmetricKey,
                                                   authenticating: associatedData(context: context, role: role)) else {
            throw SyncCryptoError.corruptBlob
        }
        return plaintext
    }

    public static func blobID(of box: Data) -> String {
        SHA256.hash(data: box).map { String(format: "%02x", $0) }.joined()
    }
}
