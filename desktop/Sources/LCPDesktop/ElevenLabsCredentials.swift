import Combine
import CryptoKit
import Foundation
import LCPContextServices
import Security

enum ElevenLabsCredentialError: LocalizedError {
    case keychain
    case missing
    case busy

    var errorDescription: String? {
        switch self {
        case .keychain:
            return "LCP could not read or update the ElevenLabs key in the Mac Keychain."
        case .missing:
            return "Open Connections → ElevenLabs to add a transcription key for this library."
        case .busy:
            return "An ElevenLabs connection update is already in progress."
        }
    }
}

/// Stores the optional ElevenLabs key separately for each local LCP library.
@MainActor
final class ElevenLabsCredentials: ObservableObject {
    private static var profiles: [String: ElevenLabsCredentials] = [:]
    private let service: String
    private let account = "ElevenLabs API key"
    private let verifyKey: (String) async throws -> ElevenLabsKeyCheck
    private var changeGeneration = 0
    @Published private(set) var status: ConnectionStatus?
    @Published private(set) var activity: String?

    static func forLibrary(_ root: URL) -> ElevenLabsCredentials {
        let path = root.resolvingSymlinksInPath().standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        if let existing = profiles[digest] { return existing }
        let value = ElevenLabsCredentials(service: "org.lcp.Desktop.elevenlabs." + digest)
        profiles[digest] = value
        return value
    }

    init(service: String, verifyKey: @escaping (String) async throws -> ElevenLabsKeyCheck = { key in
        try await ElevenLabsTranscriptionClient(apiKey: key).checkConnection()
    }) {
        self.service = service
        self.verifyKey = verifyKey
    }

    /// Browsing the Connections screen needs only item existence, never the protected key bytes.
    func refreshStatus() async {
        guard activity == nil else { return }
        let generation = changeGeneration
        let service = service
        let account = account
        let result = await Task.detached(priority: .utility) {
            var request = Self.query(service: service, account: account)
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            return SecItemCopyMatching(request as CFDictionary, nil)
        }.value
        guard !Task.isCancelled, generation == changeGeneration else { return }
        switch result {
        case errSecSuccess:
            if status?.isConfigured != true { status = .saved }
        case errSecItemNotFound: status = .disconnected
        default: status = .unavailable
        }
    }

    func apiKeyAsync() async throws -> String {
        let service = service
        let account = account
        return try await Task.detached(priority: .utility) {
            guard let bytes = try Self.read(service: service, account: account),
                  let value = String(data: bytes, encoding: .utf8) else {
                throw ElevenLabsCredentialError.missing
            }
            return try ElevenLabsTranscriptionClient.validateAPIKey(value)
        }.value
    }

    /// Checks the candidate before writing it, so a failed key never replaces
    /// a working credential.
    func checkAndSave(_ candidate: String) async throws {
        try begin("Testing and saving key…")
        defer { activity = nil }
        let key = try ElevenLabsTranscriptionClient.validateAPIKey(candidate)
        let checked = try await checkedStatus(for: key)
        try Task.checkCancellation()
        let service = service
        let account = account
        try await Task.detached(priority: .userInitiated) {
            try Self.write(Data(key.utf8), service: service, account: account)
        }.value
        status = checked
    }

    func checkSavedKey() async throws {
        try begin("Checking connection…")
        defer { activity = nil }
        do {
            let key = try await apiKeyAsync()
            try Task.checkCancellation()
            let checked = try await checkedStatus(for: key)
            try Task.checkCancellation()
            status = checked
        } catch {
            guard !Task.isCancelled else { throw CancellationError() }
            switch error {
            case ElevenLabsCredentialError.missing: status = .disconnected
            case ElevenLabsCredentialError.keychain: status = .unavailable
            default: status = .checkFailed
            }
            throw error
        }
    }

    func removeAsync() async throws {
        try begin("Disconnecting…")
        defer { activity = nil }
        let service = service
        let account = account
        try await Task.detached(priority: .utility) {
            try Self.remove(service: service, account: account)
        }.value
        status = .disconnected
    }

    private func begin(_ description: String) throws {
        try Task.checkCancellation()
        guard activity == nil else { throw ElevenLabsCredentialError.busy }
        changeGeneration += 1
        activity = description
    }

    private func checkedStatus(for key: String) async throws -> ConnectionStatus {
        switch try await verifyKey(key) {
        case .accountVerified: return .verified(.now)
        case .accountReadRestricted: return .accountReadRestricted
        }
    }

    nonisolated private static func query(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    nonisolated private static func read(service: String, account: String) throws -> Data? {
        var request = query(service: service, account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = value as? Data else {
            throw ElevenLabsCredentialError.keychain
        }
        return bytes
    }

    nonisolated private static func write(_ bytes: Data, service: String, account: String) throws {
        let request = query(service: service, account: account)
        let update = [kSecValueData as String: bytes]
        let status = SecItemUpdate(request as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw ElevenLabsCredentialError.keychain }
        var item = request
        item[kSecValueData as String] = bytes
        item[kSecAttrLabel as String] = "LCP Desktop · ElevenLabs transcription"
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw ElevenLabsCredentialError.keychain
        }
    }

    nonisolated private static func remove(service: String, account: String) throws {
        let status = SecItemDelete(query(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ElevenLabsCredentialError.keychain
        }
    }
}
