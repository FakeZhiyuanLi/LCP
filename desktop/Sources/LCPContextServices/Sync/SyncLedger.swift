import Foundation
import SQLite3

/// `sync.sqlite` in the library root, outside ContextState and portable backups: the binding to
/// (server URL, user ID, library ID), the upload position and the payload-to-blob map.
public final class SyncLedger: @unchecked Sendable {
    public static let filename = "sync.sqlite"

    public struct Binding: Equatable, Sendable {
        public let serverURL: String
        public let userID: String
        public let username: String
        public let libraryID: String
    }

    public enum Failure: LocalizedError {
        case database(String)
        public var errorDescription: String? {
            switch self {
            case .database(let detail): return "The library's sync ledger could not be read or updated (\(detail))."
            }
        }
    }

    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?
    public let fileURL: URL

    public init(libraryRoot: URL) throws {
        // SQLITE_OPEN_NOFOLLOW refuses any symlink in the path (such as /var on macOS), so use
        // the real path of the root; resolvingSymlinksInPath would turn /private/var back into /var.
        guard let real = realpath(libraryRoot.path, nil) else { throw Failure.database("library folder") }
        defer { free(real) }
        fileURL = URL(fileURLWithPath: String(cString: real), isDirectory: true).appendingPathComponent(Self.filename)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            guard FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw Failure.database("create")
            }
        }
        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.database("not a regular file") }
        guard sqlite3_open_v2(fileURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil
            throw Failure.database("open")
        }
        sqlite3_busy_timeout(db, 5_000)
        try execute("""
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS payload_blobs (digest TEXT PRIMARY KEY, blob_id TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS backed_up_revisions (revision_id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS purged_revisions (revision_id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS agent_grants (grant_id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at REAL NOT NULL,
                last_seq INTEGER NOT NULL DEFAULT 0, last_digest TEXT, last_published_at REAL, last_status TEXT, alert TEXT,
                uploaded TEXT NOT NULL DEFAULT '');
            INSERT OR IGNORE INTO meta (key, value) VALUES ('schema_version', '1');
            """)
        guard meta("schema_version") == "1" else { throw Failure.database("unsupported version") }
    }

    deinit { sqlite3_close(db) }

    // MARK: Binding

    public var binding: Binding? {
        guard let server = meta("server_url"), let user = meta("user_id"), let library = meta("library_id") else { return nil }
        return Binding(serverURL: server, userID: user, username: meta("username") ?? "", libraryID: library)
    }

    /// Binds this library to the account, creating its library ID once. A library bound to another
    /// server or user refuses with `SyncError.differentAccount`.
    @discardableResult
    public func bind(server: SyncServerURL, userID: String, username: String) throws -> Binding {
        try transaction {
            if let current = binding {
                guard current.serverURL == server.displayString, current.userID == userID else {
                    throw SyncError.differentAccount(username: current.username, server: current.serverURL)
                }
                if current.username != username { try setMeta("username", username) }
                return Binding(serverURL: current.serverURL, userID: userID, username: username, libraryID: current.libraryID)
            }
            let libraryID = meta("library_id") ?? SyncKeySchedule.randomHexID()
            try setMeta("server_url", server.displayString)
            try setMeta("user_id", userID)
            try setMeta("username", username)
            try setMeta("library_id", libraryID)
            return Binding(serverURL: server.displayString, userID: userID, username: username, libraryID: libraryID)
        }
    }

    public func requireBinding(server: SyncServerURL, userID: String) throws {
        guard let current = binding else { throw SyncError.notSignedIn }
        guard current.serverURL == server.displayString, current.userID == userID else {
            throw SyncError.differentAccount(username: current.username, server: current.serverURL)
        }
    }

    /// After the account is deleted, the library may back up to another account with a new library ID.
    public func clearBinding() throws {
        try transaction {
            try execute("""
                DELETE FROM meta WHERE key <> 'schema_version'; DELETE FROM payload_blobs; DELETE FROM backed_up_revisions;
                DELETE FROM agent_grants;
                """)
        }
    }

    public var deviceID: String? { meta("device_id") }

    /// Each sign-in, password change or reset gives this library a new device ID. Earlier IDs are
    /// kept so a grant this library published under an old ID is recognised as its own.
    public func setDeviceID(_ value: String?) throws {
        try transaction {
            if let old = meta("device_id"), old != value {
                let earlier = (meta("previous_device_ids") ?? "").split(separator: ",").map(String.init)
                try setMeta("previous_device_ids", Array((earlier + [old]).suffix(50)).joined(separator: ","))
            }
            try setMeta("device_id", value)
        }
    }

    /// This library's current and earlier device IDs.
    public var ownDeviceIDs: Set<String> {
        Set((meta("previous_device_ids") ?? "").split(separator: ",").map(String.init) + [deviceID].compactMap { $0 })
    }

    // MARK: Upload state

    public var lastUploadedSeq: Int { meta("last_seq").flatMap(Int.init) ?? 0 }
    public var serverEpoch: String? { meta("server_epoch") }
    public var lastManifestDigest: String? { meta("manifest_digest") }
    public var lastBackupAt: Date? { meta("last_backup_at").flatMap(Double.init).map(Date.init(timeIntervalSince1970:)) }
    public var lastStatus: String? { meta("last_status") }

    public var payloadBlobs: [String: String] {
        query("SELECT digest, blob_id FROM payload_blobs").reduce(into: [:]) { $0[$1[0]] = $1[1] }
    }

    public var backedUpRevisions: Set<UUID> {
        Set(query("SELECT revision_id FROM backed_up_revisions").compactMap { UUID(uuidString: $0[0]) })
    }

    public var purgedRevisions: Set<UUID> {
        Set(query("SELECT revision_id FROM purged_revisions").compactMap { UUID(uuidString: $0[0]) })
    }

    public func setStatus(_ status: String) throws { try setMeta("last_status", status) }

    /// The manifest blob of a generation post whose reply may have been lost.
    public var pendingManifestBlobID: String? { meta("pending_manifest") }
    public func setPendingManifest(_ blobID: String?) throws { try setMeta("pending_manifest", blobID) }

    /// Set when another Mac posted to this library's lineage; automatic backup waits for the student.
    public var backupConflictSeq: Int? { meta("backup_conflict_seq").flatMap(Int.init) }
    public func setBackupConflict(_ seq: Int?) throws { try setMeta("backup_conflict_seq", seq.map(String.init)) }
    public func setLastSeq(_ seq: Int) throws { try setMeta("last_seq", String(seq)) }

    public func addPurged(_ revisions: Set<UUID>) throws {
        try transaction {
            for revision in revisions { try run("INSERT OR IGNORE INTO purged_revisions (revision_id) VALUES (?)", [revision.uuidString]) }
        }
    }

    public func forgetPayloadBlobs(_ blobIDs: Set<String>) throws {
        try transaction {
            for blob in blobIDs { try run("DELETE FROM payload_blobs WHERE blob_id = ?", [blob]) }
            try setMeta("manifest_digest", nil)
        }
    }

    /// The server was restored (its epoch changed): nothing it reported before can be assumed.
    public func resetUploadState(epoch: String) throws {
        try transaction {
            try setMeta("server_epoch", epoch)
            try setMeta("manifest_digest", nil)
        }
    }

    /// Records one posted generation in one transaction.
    public func recordBackup(seq: Int, serverEpoch: String, manifestDigest: String, payloadBlobs: [String: String],
                             revisions: Set<UUID>, at date: Date) throws {
        try transaction {
            try setMeta("last_seq", String(seq))
            try setMeta("server_epoch", serverEpoch)
            try setMeta("manifest_digest", manifestDigest)
            try setMeta("last_backup_at", String(date.timeIntervalSince1970))
            try setMeta("pending_manifest", nil)
            try setMeta("backup_conflict_seq", nil)
            try execute("DELETE FROM payload_blobs; DELETE FROM backed_up_revisions;")
            for (digest, blob) in payloadBlobs { try run("INSERT INTO payload_blobs (digest, blob_id) VALUES (?, ?)", [digest, blob]) }
            for revision in revisions { try run("INSERT INTO backed_up_revisions (revision_id) VALUES (?)", [revision.uuidString]) }
        }
    }

    // MARK: SQLite

    func meta(_ key: String) -> String? {
        query("SELECT value FROM meta WHERE key = ?", [key]).first?.first
    }

    func setMeta(_ key: String, _ value: String?) throws {
        if let value { try run("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value]) }
        else { try run("DELETE FROM meta WHERE key = ?", [key]) }
    }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try executeUnlocked("BEGIN IMMEDIATE")
        do {
            let value = try work()
            try executeUnlocked("COMMIT")
            return value
        } catch {
            try? executeUnlocked("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try executeUnlocked(sql)
    }

    private func executeUnlocked(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database(String(cString: sqlite3_errmsg(db))) }
    }

    func run(_ sql: String, _ arguments: [String]) throws {
        lock.lock()
        defer { lock.unlock() }
        let statement = try prepare(sql, arguments)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.database(String(cString: sqlite3_errmsg(db))) }
    }

    func query(_ sql: String, _ arguments: [String] = []) -> [[String]] {
        lock.lock()
        defer { lock.unlock() }
        guard let statement = try? prepare(sql, arguments) else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            })
        }
        return rows
    }

    private func prepare(_ sql: String, _ arguments: [String]) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Failure.database(String(cString: sqlite3_errmsg(db)))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, argument) in arguments.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), argument, -1, transient)
        }
        return statement
    }
}
