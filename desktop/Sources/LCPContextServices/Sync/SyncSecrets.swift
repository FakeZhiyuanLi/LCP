import CryptoKit
import Foundation
import Security

/// Per-library secrets. The password itself is never stored.
public enum SyncSecretItem: String, CaseIterable, Sendable {
    case deviceToken = "device token"
    case dataKey = "data key"
    case loginMarker = "login marker"
}

public protocol SyncSecretStore: Sendable {
    func read(_ item: SyncSecretItem) throws -> Data?
    func write(_ value: Data, _ item: SyncSecretItem) throws
    func remove(_ item: SyncSecretItem) throws
}

public struct SyncKeychainError: LocalizedError, Equatable {
    public let status: OSStatus
    public var errorDescription: String? { "LCP could not read or update its LCP Sync items in the Mac Keychain (\(status))." }
}

/// Generic-password items under `org.lcp.Desktop.sync.<SHA-256 of the library root>`, never
/// synchronized, in the login (file-based) keychain like ElevenLabsCredentials. They request
/// `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, but the file-based keychain does not enforce
/// accessibility classes: the login keychain's lock and the item's access list (other apps must
/// ask) protect them. The data-protection keychain (`kSecUseDataProtectionKeychain`) would enforce
/// the class but needs an application-identifier entitlement this ad-hoc-signed app lacks.
public struct KeychainSyncSecretStore: SyncSecretStore {
    public let service: String

    public init(libraryRoot: URL) {
        let path = libraryRoot.resolvingSymlinksInPath().standardizedFileURL.path
        service = "org.lcp.Desktop.sync." + SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func query(_ item: SyncSecretItem) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: item.rawValue, kSecAttrSynchronizable as String: false]
    }

    func newItemAttributes(_ item: SyncSecretItem, value: Data) -> [String: Any] {
        var attributes = query(item)
        attributes[kSecValueData as String] = value
        attributes[kSecAttrLabel as String] = "LCP Desktop · LCP Sync \(item.rawValue)"
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return attributes
    }

    public func read(_ item: SyncSecretItem) throws -> Data? {
        var request = query(item)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw SyncKeychainError(status: status) }
        return data
    }

    public func write(_ value: Data, _ item: SyncSecretItem) throws {
        let status = SecItemUpdate(query(item) as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw SyncKeychainError(status: status) }
        let added = SecItemAdd(newItemAttributes(item, value: value) as CFDictionary, nil)
        guard added == errSecSuccess else { throw SyncKeychainError(status: added) }
    }

    public func remove(_ item: SyncSecretItem) throws {
        let status = SecItemDelete(query(item) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SyncKeychainError(status: status) }
    }
}

/// For tests and previews.
public final class InMemorySyncSecretStore: SyncSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SyncSecretItem: Data] = [:]
    public init() {}
    public func read(_ item: SyncSecretItem) throws -> Data? { lock.withLock { items[item] } }
    public func write(_ value: Data, _ item: SyncSecretItem) throws { lock.withLock { items[item] = value } }
    public func remove(_ item: SyncSecretItem) throws { lock.withLock { _ = items.removeValue(forKey: item) } }
}
