import CryptoKit
import Foundation
@testable import LCPContextServices

/// An in-process LCP Sync server for tests. It follows the routes, bodies and error codes in
/// sync/lcp_sync (auth_routes.py and data_routes.py) closely enough for client and flow tests,
/// keeps everything in memory, and is reached only through `SyncStubProtocol` on a fictional
/// `.test` host. Nothing here touches the network.
final class SyncStubServer: @unchecked Sendable {
    struct User {
        var userID: String
        var username: String
        var salt: Data
        var authKey: Data
        var wrappedKey: Data
        var recoveryWrappedKey: Data
        var epoch = ""
        var deleteDueAt: Int?
        var bytesUsed = 0
    }

    struct Library {
        var latestSeq = 0
        var createdAt: Int
        var blobs: [String: Data] = [:]
        var generations: [Generation] = []
    }

    struct Generation {
        var seq: Int
        var manifestBlobID: String
        var referenced: [String]
        var createdAt: Int
    }

    struct Fault {
        let matches: (String, String) -> Bool
        let status: Int
        let headers: [String: String]
        let body: Data
        var redirectTo: URL?
    }

    struct Recorded: Equatable {
        let method: String
        let path: String
    }

    private static let lock = NSLock()
    private static var servers: [String: SyncStubServer] = [:]
    private static var counter = 0

    let host: String
    let lock = NSLock()
    var users: [String: User] = [:]
    var invites: Set<String> = []
    var resetCodes: [String: String] = [:]
    var tokens: [String: (userID: String, deviceID: String)] = [:]
    var devices: [String: (userID: String, name: String, createdAt: Int)] = [:]
    var markers: Set<String> = []
    var receivedLoginMarkers: [String?] = []
    var libraries: [String: Library] = [:]
    var serverEpoch = "00000000000000000001-aaaaaaaa"
    var faults: [Fault] = []
    var requests: [Recorded] = []
    var now = 1_800_000_000
    var agentGrants: [String: StubGrant] = [:]
    var agentGrantOrder: [String] = []
    let quotaBytes = 250 * 1_024 * 1_024

    init() {
        Self.lock.lock()
        Self.counter += 1
        host = "sync-stub-\(Self.counter).test"
        Self.lock.unlock()
        Self.lock.withLock { Self.servers[host] = self }
    }

    deinit { Self.lock.withLock { _ = Self.servers.removeValue(forKey: host) } }

    static func server(for host: String?) -> SyncStubServer? {
        guard let host else { return nil }
        return lock.withLock { servers[host] }
    }

    var serverURL: SyncServerURL { try! SyncServerURL("https://\(host)") }

    var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SyncStubProtocol.self]
        return configuration
    }

    func client(sleeps: SleepRecorder = SleepRecorder()) -> SyncHTTPClient {
        SyncHTTPClient(server: serverURL, configuration: configuration, sleep: { try await sleeps.record($0) })
    }

    // MARK: Test controls

    func addInvite(_ code: String = "fictional-invite-code") { lock.withLock { _ = invites.insert(code) } }
    func addResetCode(_ code: String, for username: String) {
        lock.withLock {
            guard let user = users.values.first(where: { $0.username == username }) else { return }
            resetCodes[code] = user.userID
        }
    }

    func inject(_ method: String? = nil, pathSuffix: String, status: Int, headers: [String: String] = [:],
                body: Any? = nil, rawBody: Data? = nil, redirectTo: URL? = nil) {
        let data = rawBody ?? (body.map { try! JSONSerialization.data(withJSONObject: $0) } ?? Data())
        lock.withLock {
            faults.append(Fault(matches: { m, p in (method == nil || m == method) && p.hasSuffix(pathSuffix) },
                                status: status, headers: headers, body: data, redirectTo: redirectTo))
        }
    }

    func recorded(_ method: String, _ suffix: String) -> [Recorded] {
        lock.withLock { requests.filter { $0.method == method && $0.path.hasSuffix(suffix) } }
    }

    func recordedRequests() -> [Recorded] { lock.withLock { requests } }
    func resetLog() { lock.withLock { requests.removeAll() } }

    func removeBlob(_ blobID: String) {
        lock.withLock { for key in libraries.keys { libraries[key]?.blobs.removeValue(forKey: blobID) } }
    }

    func corruptBlob(_ blobID: String) {
        lock.withLock {
            for key in libraries.keys where libraries[key]?.blobs[blobID] != nil {
                libraries[key]?.blobs[blobID]?[0] ^= 0xff
            }
        }
    }

    func blob(_ blobID: String) -> Data? {
        lock.withLock { libraries.values.compactMap { $0.blobs[blobID] }.first }
    }

    func allBlobs() -> [String: Data] {
        lock.withLock { libraries.values.reduce(into: [:]) { $0.merge($1.blobs) { a, _ in a } } }
    }

    func generations(of libraryID: String) -> [Generation] {
        lock.withLock { libraries.first { $0.key.hasSuffix(":" + libraryID) }?.value.generations ?? [] }
    }

    func rotateEpoch() { lock.withLock { serverEpoch = "0000000000000000\(Int.random(in: 1000...9999))-bbbbbbbb" } }

    // MARK: Request handling

    func handle(method: String, url: URL, headers: [String: String], body: Data) -> (Int, [String: String], Data, URL?) {
        lock.lock()
        defer { lock.unlock() }
        let path = url.path
        requests.append(Recorded(method: method, path: path))
        if let index = faults.firstIndex(where: { $0.matches(method, path) }) {
            let fault = faults.remove(at: index)
            return (fault.status, fault.headers, fault.body, fault.redirectTo)
        }
        if path.hasPrefix("/api/agent/v1/") {
            return handleAgent(method: method, url: url, headers: headers, body: body)
        }
        let prefix = "/api/sync/v1"
        guard path.hasPrefix(prefix) else { return error(404, "not_found") }
        let route = String(path.dropFirst(prefix.count))
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        switch (method, route) {
        case ("POST", "/auth/prelogin"): return prelogin(json)
        case ("POST", "/auth/register"): return register(json)
        case ("POST", "/auth/login"): return login(json)
        case ("POST", "/auth/reset"): return reset(json)
        default: break
        }
        guard let bearer = headers["Authorization"], bearer.hasPrefix("Bearer "),
              let who = tokens[String(bearer.dropFirst(7))] else { return error(401, "unauthorized") }
        let parts = route.split(separator: "/").map(String.init)
        switch (method, parts) {
        case ("POST", ["auth", "logout"]):
            tokens.removeValue(forKey: String(bearer.dropFirst(7)))
            devices.removeValue(forKey: who.deviceID)
            return (204, [:], Data(), nil)
        case ("GET", ["account"]):
            let user = users[who.userID]!
            return ok(["user_id": user.userID, "username": user.username, "bytes_used": user.bytesUsed,
                       "quota_bytes": quotaBytes, "created_at": now, "delete_due_at": user.deleteDueAt as Any? ?? NSNull()])
        case ("POST", ["account", "password"]): return changePassword(json, who: who)
        case ("POST", ["account", "delete"]):
            guard checkAuthKey(json["auth_key"], who.userID) else { return error(403, "invalid_credentials") }
            guard json["username"] as? String == users[who.userID]?.username else { return error(403, "invalid_credentials") }
            let due = now + 7 * 86_400
            users[who.userID]?.deleteDueAt = due
            tokens = tokens.filter { $0.value.userID != who.userID }
            return (202, ["Content-Type": "application/json"], encode(["delete_due_at": due]), nil)
        case ("GET", ["devices"]):
            let list = devices.filter { $0.value.userID == who.userID }.sorted { $0.key < $1.key }.map {
                ["device_id": $0.key, "name": $0.value.name, "created_at": $0.value.createdAt,
                 "last_used_at": now, "current": $0.key == who.deviceID] as [String: Any]
            }
            return ok(["devices": list])
        case ("POST", let p) where p.count == 3 && p[0] == "devices" && p[2] == "revoke":
            guard checkAuthKey(json["auth_key"], who.userID) else { return error(403, "invalid_credentials") }
            guard devices[p[1]]?.userID == who.userID else { return error(404, "not_found") }
            devices.removeValue(forKey: p[1])
            tokens = tokens.filter { $0.value.deviceID != p[1] }
            return (204, [:], Data(), nil)
        case ("GET", ["libraries"]):
            let list = libraries.filter { $0.key.hasPrefix(who.userID + ":") }.sorted { $0.key < $1.key }.map { key, library in
                ["library_id": String(key.split(separator: ":")[1]), "latest_seq": library.latestSeq,
                 "created_at": library.createdAt, "generation_count": library.generations.count,
                 "latest_generation_at": library.generations.last.map { $0.createdAt as Any } ?? NSNull(),
                 "blob_count": library.blobs.count, "bytes": library.blobs.values.reduce(0) { $0 + $1.count }] as [String: Any]
            }
            return ok(["libraries": list, "server_epoch": epoch(who.userID)])
        case ("POST", let p) where p.count == 3 && p[0] == "libraries" && p[2] == "delete":
            guard checkAuthKey(json["auth_key"], who.userID) else { return error(403, "invalid_credentials") }
            guard libraries.removeValue(forKey: who.userID + ":" + p[1]) != nil else { return error(404, "not_found") }
            return (204, [:], Data(), nil)
        case ("POST", let p) where p.count == 4 && p[0] == "libraries" && p[2] == "blobs" && p[3] == "missing":
            return missing(json, library: p[1], userID: who.userID)
        case (_, let p) where p.count == 4 && p[0] == "libraries" && p[2] == "blobs":
            return blobRoute(method: method, library: p[1], blobID: p[3], body: body, userID: who.userID)
        case ("POST", let p) where p.count == 3 && p[0] == "libraries" && p[2] == "generations":
            return postGeneration(json, library: p[1], userID: who.userID)
        case ("GET", let p) where p.count == 3 && p[0] == "libraries" && p[2] == "generations":
            guard let library = libraries[who.userID + ":" + p[1]] else { return error(404, "not_found") }
            let limit = query.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 50
            let before = query.first { $0.name == "before_seq" }?.value.flatMap(Int.init) ?? Int.max
            let rows = library.generations.filter { $0.seq < before }.sorted { $0.seq > $1.seq }.prefix(limit).map {
                ["seq": $0.seq, "manifest_blob_id": $0.manifestBlobID, "blob_count": $0.referenced.count,
                 "bytes": $0.referenced.reduce(0) { total, id in total + (library.blobs[id]?.count ?? 0) },
                 "created_at": $0.createdAt] as [String: Any]
            }
            return ok(["latest_seq": library.latestSeq, "generations": Array(rows), "server_epoch": epoch(who.userID)])
        case ("POST", let p) where p.count == 4 && p[0] == "libraries" && p[2] == "generations" && p[3] == "expire":
            guard checkAuthKey(json["auth_key"], who.userID) else { return error(403, "invalid_credentials") }
            let key = who.userID + ":" + p[1]
            guard var library = libraries[key] else { return error(404, "not_found") }
            let chosen = (json["seqs"] as? [Int]).map(Set.init) ?? Set(library.generations.map(\.seq).filter { $0 < (json["before_seq"] as? Int ?? 0) })
            if json["include_latest"] as? Bool != true, chosen.contains(library.latestSeq) {
                return (409, ["Content-Type": "application/json"], encode(["error": "latest_generation", "latest_seq": library.latestSeq]), nil)
            }
            library.generations.removeAll { chosen.contains($0.seq) }
            libraries[key] = library
            return ok(["expired": chosen.sorted()])
        default:
            return error(404, "not_found")
        }
    }

    private func prelogin(_ json: [String: Any]) -> (Int, [String: String], Data, URL?) {
        guard let username = json["username"] as? String else { return error(400, "invalid_request") }
        let salt = users.values.first { $0.username == username }?.salt ?? Data(SHA256.hash(data: Data(username.utf8)).prefix(16))
        return ok(["salt": salt.base64EncodedString()])
    }

    private func register(_ json: [String: Any]) -> (Int, [String: String], Data, URL?) {
        guard let code = json["invite_code"] as? String, let userID = json["user_id"] as? String,
              let username = json["username"] as? String, let authKey = decode(json["auth_key"], size: 32),
              let salt = decode(json["salt"], size: 16), let wrap = decode(json["wrapped_key"]),
              let recovery = decode(json["recovery_wrapped_key"]), userID.count == 32 else { return error(400, "invalid_request") }
        guard invites.contains(code) else { return error(403, "invalid_invite") }
        guard !users.values.contains(where: { $0.username == username }) else { return error(409, "username_taken") }
        guard users[userID] == nil else { return error(409, "user_id_taken") }
        invites.remove(code)
        users[userID] = User(userID: userID, username: username, salt: salt, authKey: authKey, wrappedKey: wrap, recoveryWrappedKey: recovery)
        let (token, device) = issueToken(userID, name: json["device_name"] as? String ?? "Mac")
        return (201, ["Content-Type": "application/json"], encode([
            "token": token, "device_id": device, "user_id": userID, "login_marker": issueMarker(), "server_epoch": epoch(userID),
        ]), nil)
    }

    private func login(_ json: [String: Any]) -> (Int, [String: String], Data, URL?) {
        receivedLoginMarkers.append(json["login_marker"] as? String)
        guard let username = json["username"] as? String, let key = decode(json["auth_key"], size: 32) else {
            return error(400, "invalid_request")
        }
        guard let user = users.values.first(where: { $0.username == username }), user.authKey == key else {
            return error(401, "invalid_credentials")
        }
        if user.deleteDueAt != nil { return error(403, "account_pending_deletion") }
        let (token, device) = issueToken(user.userID, name: json["device_name"] as? String ?? "Mac")
        return ok(["token": token, "device_id": device, "user_id": user.userID,
                   "wrapped_key": user.wrappedKey.base64EncodedString(),
                   "recovery_wrapped_key": user.recoveryWrappedKey.base64EncodedString(),
                   "login_marker": issueMarker(), "server_epoch": epoch(user.userID)])
    }

    private func reset(_ json: [String: Any]) -> (Int, [String: String], Data, URL?) {
        guard let code = json["reset_code"] as? String, let salt = decode(json["new_salt"], size: 16),
              let key = decode(json["new_auth_key"], size: 32) else { return error(400, "invalid_request") }
        guard let userID = resetCodes.removeValue(forKey: code), var user = users[userID] else {
            return error(403, "invalid_reset_code")
        }
        user.salt = salt
        user.authKey = key
        if let wrap = decode(json["new_wrapped_key"]) { user.wrappedKey = wrap }
        users[userID] = user
        tokens = tokens.filter { $0.value.userID != userID }
        devices = devices.filter { $0.value.userID != userID }
        retireAgentTokens(userID)
        let (token, device) = issueToken(userID, name: "Mac")
        return ok(["token": token, "device_id": device, "user_id": userID,
                   "wrapped_key": user.wrappedKey.base64EncodedString(),
                   "recovery_wrapped_key": user.recoveryWrappedKey.base64EncodedString(),
                   "login_marker": issueMarker(), "server_epoch": epoch(userID)])
    }

    private func changePassword(_ json: [String: Any], who: (userID: String, deviceID: String)) -> (Int, [String: String], Data, URL?) {
        guard checkAuthKey(json["current_auth_key"], who.userID) else { return error(403, "invalid_credentials") }
        guard let salt = decode(json["new_salt"], size: 16), let key = decode(json["new_auth_key"], size: 32),
              let wrap = decode(json["new_wrapped_key"]) else { return error(400, "invalid_request") }
        users[who.userID]?.salt = salt
        users[who.userID]?.authKey = key
        users[who.userID]?.wrappedKey = wrap
        let name = devices[who.deviceID]?.name ?? "Mac"
        retireAgentTokens(who.userID)
        tokens = tokens.filter { $0.value.userID != who.userID }
        devices = devices.filter { $0.value.userID != who.userID }
        let (token, device) = issueToken(who.userID, name: name)
        return ok(["token": token, "device_id": device, "wrapped_key": wrap.base64EncodedString(),
                   "recovery_wrapped_key": users[who.userID]!.recoveryWrappedKey.base64EncodedString()])
    }

    private func blobRoute(method: String, library: String, blobID: String, body: Data, userID: String) -> (Int, [String: String], Data, URL?) {
        let key = userID + ":" + library
        switch method {
        case "PUT":
            guard SHA256.hash(data: body).map({ String(format: "%02x", $0) }).joined() == blobID else {
                return error(400, "digest_mismatch")
            }
            var entry = libraries[key] ?? Library(createdAt: now)
            let created = entry.blobs[blobID] == nil
            entry.blobs[blobID] = body
            libraries[key] = entry
            if created { users[userID]?.bytesUsed += body.count }
            return (created ? 201 : 200, ["Content-Type": "application/json"], encode(["created": created]), nil)
        case "GET":
            guard let data = libraries[key]?.blobs[blobID] else { return error(404, "not_found") }
            return (200, ["Content-Type": "application/octet-stream"], data, nil)
        case "HEAD":
            guard let data = libraries[key]?.blobs[blobID] else { return (404, [:], Data(), nil) }
            return (200, ["Content-Length": String(data.count)], Data(), nil)
        default:
            return error(405, "method_not_allowed")
        }
    }

    private func missing(_ json: [String: Any], library: String, userID: String) -> (Int, [String: String], Data, URL?) {
        guard let ids = json["ids"] as? [String], ids.count <= 1_000 else { return error(400, "invalid_request") }
        let stored = libraries[userID + ":" + library]?.blobs ?? [:]
        return ok(["missing": ids.filter { stored[$0] == nil }])
    }

    private func postGeneration(_ json: [String: Any], library: String, userID: String) -> (Int, [String: String], Data, URL?) {
        guard let manifest = json["manifest_blob_id"] as? String, let referenced = json["referenced_blob_ids"] as? [String],
              let base = json["base_seq"] as? Int, !referenced.isEmpty else { return error(400, "invalid_request") }
        guard Set(referenced).count == referenced.count else { return error(400, "duplicate_blob_ids") }
        guard referenced.contains(manifest) else { return error(400, "manifest_not_referenced") }
        let key = userID + ":" + library
        var entry = libraries[key] ?? Library(createdAt: now)
        let absent = referenced.filter { entry.blobs[$0] == nil }
        guard absent.isEmpty else {
            return (400, ["Content-Type": "application/json"], encode(["error": "missing_blobs", "missing": absent]), nil)
        }
        guard base == entry.latestSeq else {
            return (409, ["Content-Type": "application/json"], encode(["error": "stale_base_seq", "latest_seq": entry.latestSeq]), nil)
        }
        entry.latestSeq += 1
        now += 60
        entry.generations.append(Generation(seq: entry.latestSeq, manifestBlobID: manifest, referenced: referenced, createdAt: now))
        libraries[key] = entry
        return (201, ["Content-Type": "application/json"], encode(["seq": entry.latestSeq, "server_epoch": epoch(userID)]), nil)
    }

    /// Password changes and resets retire every agent token; grants and shares remain (rotation_required).
    private func retireAgentTokens(_ userID: String) {
        for key in agentGrants.keys where agentGrants[key]?.userID == userID { agentGrants[key]?.token = nil }
    }

    private func epoch(_ userID: String) -> String { max(serverEpoch, users[userID]?.epoch ?? "") }

    private func issueToken(_ userID: String, name: String) -> (String, String) {
        let token = "lcps_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let device = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        tokens[token] = (userID, device)
        devices[device] = (userID, name, now)
        return (token, device)
    }

    private func issueMarker() -> String {
        let marker = "lcpm_" + UUID().uuidString
        markers.insert(marker)
        return marker
    }

    func checkAuthKey(_ value: Any?, _ userID: String) -> Bool {
        guard let key = decode(value, size: 32) else { return false }
        return users[userID]?.authKey == key
    }

    func decode(_ value: Any?, size: Int? = nil) -> Data? {
        guard let text = value as? String, let data = Data(base64Encoded: text) else { return nil }
        if let size, data.count != size { return nil }
        return data
    }

    func encode(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }
    func ok(_ object: [String: Any]) -> (Int, [String: String], Data, URL?) {
        (200, ["Content-Type": "application/json"], encode(object), nil)
    }
    func error(_ status: Int, _ code: String) -> (Int, [String: String], Data, URL?) {
        (status, ["Content-Type": "application/json"], encode(["error": code]), nil)
    }
}

final class SyncStubProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let server = SyncStubServer.server(for: url.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
            stream.close()
        }
        let headers = request.allHTTPHeaderFields ?? [:]
        let (status, responseHeaders, data, redirect) = server.handle(method: request.httpMethod ?? "GET", url: url,
                                                                      headers: headers, body: body)
        var fields = responseHeaders
        if fields["Content-Length"] == nil { fields["Content-Length"] = String(data.count) }
        if let redirect { fields["Location"] = redirect.absoluteString }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
        if let redirect {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirect), redirectResponse: response)
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

actor SleepRecorder {
    private(set) var delays: [TimeInterval] = []
    func record(_ delay: TimeInterval) { delays.append(delay) }
}
