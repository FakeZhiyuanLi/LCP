import Foundation

public struct SyncRetryPolicy: Sendable {
    public var maxAttempts: Int
    public var maxDelay: TimeInterval

    public init(maxAttempts: Int = 4, maxDelay: TimeInterval = 60) {
        self.maxAttempts = max(1, maxAttempts); self.maxDelay = maxDelay
    }
}

/// Every `/api/sync/v1` route. HTTPS only, no redirects, bounded responses, and back-off on 429
/// (honouring `Retry-After`) and 503. The client keeps no credentials; callers pass the token.
public final class SyncHTTPClient: @unchecked Sendable {
    public static let jsonLimit = 1_024 * 1_024
    public static let blobLimit = 32 * 1_024 * 1_024 + 4_096

    public let server: SyncServerURL
    private let configuration: URLSessionConfiguration
    private let retry: SyncRetryPolicy
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(server: SyncServerURL, configuration: URLSessionConfiguration = .ephemeral,
                retry: SyncRetryPolicy = SyncRetryPolicy(),
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        let config = configuration.copy() as! URLSessionConfiguration
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 15 * 60
        self.server = server
        self.configuration = config
        self.retry = retry
        self.sleep = sleep
    }

    // MARK: Accounts

    public func prelogin(username: String) async throws -> Data {
        struct Response: Decodable { let salt: String }
        let response: Response = try await json("POST", "/auth/prelogin", body: ["username": username])
        guard let salt = Data(base64Encoded: response.salt), salt.count == SyncKeySchedule.saltByteCount else {
            throw SyncError.invalidResponse
        }
        return salt
    }

    public func register(_ request: SyncRegisterRequest) async throws -> SyncAuthResponse {
        try await auth("/auth/register", body: [
            "invite_code": request.inviteCode, "user_id": request.userID, "username": request.username,
            "auth_key": request.authKey.base64EncodedString(), "salt": request.salt.base64EncodedString(),
            "wrapped_key": request.wrappedKey.base64EncodedString(),
            "recovery_wrapped_key": request.recoveryWrappedKey.base64EncodedString(), "device_name": request.deviceName,
        ])
    }

    public func login(_ request: SyncLoginRequest) async throws -> SyncAuthResponse {
        var body: [String: Any] = ["username": request.username, "auth_key": request.authKey.base64EncodedString(),
                                   "device_name": request.deviceName]
        if let marker = request.loginMarker { body["login_marker"] = marker }
        return try await auth("/auth/login", body: body)
    }

    public func logout(token: String) async throws {
        _ = try await send("POST", "/auth/logout", token: token, body: try Self.encode([:]))
    }

    public func completeReset(_ request: SyncResetRequest) async throws -> SyncAuthResponse {
        var body: [String: Any] = ["reset_code": request.resetCode, "new_salt": request.newSalt.base64EncodedString(),
                                   "new_auth_key": request.newAuthKey.base64EncodedString()]
        if let wrap = request.newWrappedKey { body["new_wrapped_key"] = wrap.base64EncodedString() }
        return try await auth("/auth/reset", body: body)
    }

    public func account(token: String) async throws -> SyncAccountInfo {
        try await json("GET", "/account", token: token)
    }

    public func changePassword(token: String, _ request: SyncPasswordChangeRequest) async throws -> SyncPasswordChangeResponse {
        struct Response: Decodable {
            let token: String, device_id: String, wrapped_key: String, recovery_wrapped_key: String
        }
        let response: Response = try await json("POST", "/account/password", token: token, body: [
            "current_auth_key": request.currentAuthKey.base64EncodedString(), "new_salt": request.newSalt.base64EncodedString(),
            "new_auth_key": request.newAuthKey.base64EncodedString(), "new_wrapped_key": request.newWrappedKey.base64EncodedString(),
        ])
        guard let wrap = Data(base64Encoded: response.wrapped_key), let recovery = Data(base64Encoded: response.recovery_wrapped_key) else {
            throw SyncError.invalidResponse
        }
        return SyncPasswordChangeResponse(token: response.token, deviceID: response.device_id, wrappedKey: wrap, recoveryWrappedKey: recovery)
    }

    /// Returns `delete_due_at` (Unix seconds): the server holds the account for 7 days.
    public func deleteAccount(token: String, authKey: Data, username: String) async throws -> Int {
        struct Response: Decodable { let delete_due_at: Int }
        let response: Response = try await json("POST", "/account/delete", token: token,
                                                body: ["auth_key": authKey.base64EncodedString(), "username": username])
        return response.delete_due_at
    }

    public func devices(token: String) async throws -> [SyncDevice] {
        struct Response: Decodable { let devices: [SyncDevice] }
        let response: Response = try await json("GET", "/devices", token: token)
        return response.devices
    }

    public func revokeDevice(token: String, deviceID: String, authKey: Data) async throws {
        try Self.requireHexID(deviceID)
        _ = try await send("POST", "/devices/\(deviceID)/revoke", token: token,
                           body: try Self.encode(["auth_key": authKey.base64EncodedString()]))
    }

    // MARK: Libraries, blobs and generations

    public func libraries(token: String) async throws -> SyncLibraryList {
        try await json("GET", "/libraries", token: token)
    }

    public func deleteLibrary(token: String, libraryID: String, authKey: Data) async throws {
        try Self.requireHexID(libraryID)
        _ = try await send("POST", "/libraries/\(libraryID)/delete", token: token,
                           body: try Self.encode(["auth_key": authKey.base64EncodedString()]))
    }

    /// Returns true when the server created the blob, false when it already had it.
    public func putBlob(token: String, libraryID: String, blobID: String, data: Data) async throws -> Bool {
        struct Response: Decodable { let created: Bool }
        try Self.requireHexID(libraryID)
        guard data.count <= Self.blobLimit else { throw SyncError.server(SyncServerError(status: 413, code: "body_too_large")) }
        let (body, _) = try await send("PUT", "/libraries/\(libraryID)/blobs/\(try Self.blobPath(blobID))", token: token,
                                       body: data, contentType: "application/octet-stream")
        return try Self.decode(Response.self, body).created
    }

    public func getBlob(token: String, libraryID: String, blobID: String) async throws -> Data {
        try Self.requireHexID(libraryID)
        return try await send("GET", "/libraries/\(libraryID)/blobs/\(try Self.blobPath(blobID))", token: token,
                              limit: Self.blobLimit).0
    }

    /// The stored size, or nil when the server does not have the blob.
    public func headBlob(token: String, libraryID: String, blobID: String) async throws -> Int? {
        try Self.requireHexID(libraryID)
        do {
            let (_, response) = try await send("HEAD", "/libraries/\(libraryID)/blobs/\(try Self.blobPath(blobID))", token: token)
            return response.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init)
        } catch SyncError.server(let failure) where failure.status == 404 { return nil }
    }

    public func missingBlobs(token: String, libraryID: String, ids: [String]) async throws -> [String] {
        struct Response: Decodable { let missing: [String] }
        try Self.requireHexID(libraryID)
        guard ids.count <= 1_000 else { throw SyncError.invalidResponse }
        let response: Response = try await json("POST", "/libraries/\(libraryID)/blobs/missing", token: token, body: ["ids": ids])
        return response.missing
    }

    public func postGeneration(token: String, libraryID: String, manifestBlobID: String, referencedBlobIDs: [String],
                               baseSeq: Int) async throws -> SyncGenerationPosted {
        try Self.requireHexID(libraryID)
        return try await json("POST", "/libraries/\(libraryID)/generations", token: token, body: [
            "manifest_blob_id": manifestBlobID, "referenced_blob_ids": referencedBlobIDs, "base_seq": baseSeq,
        ])
    }

    public func generations(token: String, libraryID: String, limit: Int = 50, beforeSeq: Int? = nil) async throws -> SyncGenerationList {
        try Self.requireHexID(libraryID)
        var query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 500)))]
        if let beforeSeq { query.append(URLQueryItem(name: "before_seq", value: String(beforeSeq))) }
        return try await json("GET", "/libraries/\(libraryID)/generations", token: token, query: query)
    }

    public func expireGenerations(token: String, libraryID: String, authKey: Data, seqs: [Int]? = nil, beforeSeq: Int? = nil,
                                  includeLatest: Bool = false) async throws -> [Int] {
        struct Response: Decodable { let expired: [Int] }
        try Self.requireHexID(libraryID)
        var body: [String: Any] = ["auth_key": authKey.base64EncodedString(), "include_latest": includeLatest]
        if let seqs { body["seqs"] = seqs }
        if let beforeSeq { body["before_seq"] = beforeSeq }
        let response: Response = try await json("POST", "/libraries/\(libraryID)/generations/expire", token: token, body: body)
        return response.expired
    }

    // MARK: Transport

    private func auth(_ path: String, body: [String: Any]) async throws -> SyncAuthResponse {
        struct Response: Decodable {
            let token: String, device_id: String, user_id: String
            let login_marker: String?, server_epoch: String?, wrapped_key: String?, recovery_wrapped_key: String?
        }
        let response: Response = try await json("POST", path, body: body)
        func bytes(_ value: String?) throws -> Data? {
            guard let value else { return nil }
            guard let data = Data(base64Encoded: value) else { throw SyncError.invalidResponse }
            return data
        }
        return SyncAuthResponse(token: response.token, deviceID: response.device_id, userID: response.user_id,
                                loginMarker: response.login_marker, serverEpoch: response.server_epoch,
                                wrappedKey: try bytes(response.wrapped_key), recoveryWrappedKey: try bytes(response.recovery_wrapped_key))
    }

    private func json<T: Decodable>(_ method: String, _ path: String, token: String? = nil, query: [URLQueryItem] = [],
                                    body: [String: Any]? = nil) async throws -> T {
        try await json(method, url: server.url(path, query: query), token: token, body: body)
    }

    /// A JSON request to any route of this server (the sync API or the agent API).
    func json<T: Decodable>(_ method: String, url: URL, token: String?, body: [String: Any]? = nil) async throws -> T {
        let encoded = try body.map(Self.encode)
        let (data, _) = try await send(method, url: url, token: token, body: encoded)
        return try Self.decode(T.self, data)
    }

    private func send(_ method: String, _ path: String, token: String? = nil, query: [URLQueryItem] = [], body: Data? = nil,
                      contentType: String = "application/json", limit: Int = SyncHTTPClient.jsonLimit) async throws -> (Data, HTTPURLResponse) {
        try await send(method, url: server.url(path, query: query), token: token, body: body, contentType: contentType, limit: limit)
    }

    /// HTTPS only, no redirects, bounded responses, and back-off on 429 and 503.
    func send(_ method: String, url: URL, token: String?, body: Data? = nil, contentType: String = "application/json",
              limit: Int = SyncHTTPClient.jsonLimit) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token {
            guard !token.isEmpty, token.utf8.count <= 128,
                  token.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { throw SyncError.notSignedIn }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await perform(request, limit: limit, isHead: method == "HEAD")
            } catch SyncError.server(let failure) where [429, 503].contains(failure.status) && attempt + 1 < retry.maxAttempts {
                let delay = failure.retryAfter.map { min(TimeInterval($0), retry.maxDelay) } ?? min(pow(2, Double(attempt)), retry.maxDelay)
                attempt += 1
                try await sleep(max(0, delay))
            }
        }
    }

    private func perform(_ request: URLRequest, limit: Int, isHead: Bool) async throws -> (Data, HTTPURLResponse) {
        let (stream, continuation) = AsyncThrowingStream<(Data, HTTPURLResponse), Error>.makeStream()
        let collector = SyncResponseCollector(limit: limit, isHead: isHead, result: continuation)
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        continuation.onTermination = { @Sendable [weak task] _ in task?.cancel() }
        task.resume()
        for try await (data, response) in stream {
            guard (200..<300).contains(response.statusCode) else {
                throw SyncError.server(Self.serverError(status: response.statusCode, body: data, response: response))
            }
            return (data, response)
        }
        throw CancellationError()
    }

    static func serverError(status: Int, body: Data, response: HTTPURLResponse) -> SyncServerError {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        // nginx's own 429 and 503 have no JSON body; they are still rate limiting and a busy server.
        let fallback = [404: "not_found", 429: "rate_limited", 503: "busy"][status] ?? "http_error"
        let code = object?["error"] as? String ?? fallback
        let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        return SyncServerError(status: status, code: String(code.prefix(64)), retryAfter: retryAfter.map { max(0, $0) },
                               latestSeq: object?["latest_seq"] as? Int,
                               missing: (object?["missing"] as? [String]).map { Array($0.prefix(15_000)) })
    }

    static func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw SyncError.invalidResponse }
    }

    static func requireHexID(_ value: String) throws {
        guard value.utf8.count == 32, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw SyncError.invalidResponse
        }
    }

    private static func blobPath(_ value: String) throws -> String {
        guard value.utf8.count == 64, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw SyncError.invalidResponse
        }
        return value
    }
}

/// URLSession serializes callbacks for one request on its delegate queue.
private final class SyncResponseCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let errorBodyLimit = 64 * 1_024
    private let limit: Int
    private let isHead: Bool
    private let result: AsyncThrowingStream<(Data, HTTPURLResponse), Error>.Continuation
    private var data = Data()
    private var response: HTTPURLResponse?
    private var failure: Error?
    private var discardsErrorBody = false

    init(limit: Int, isHead: Bool, result: AsyncThrowingStream<(Data, HTTPURLResponse), Error>.Continuation) {
        self.limit = limit; self.isHead = isHead; self.result = result
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        fail(SyncError.redirectRefused)
        completionHandler(nil)
        task.cancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard failure == nil, let http = response as? HTTPURLResponse, http.url?.scheme?.lowercased() == "https" else {
            fail(failure ?? SyncError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        guard !(300..<400).contains(http.statusCode) else {
            fail(SyncError.redirectRefused)
            completionHandler(.cancel)
            return
        }
        if !isHead, (200..<300).contains(http.statusCode), http.expectedContentLength > Int64(limit) {
            fail(SyncError.responseTooLarge)
            completionHandler(.cancel)
            return
        }
        self.response = http
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard failure == nil, !discardsErrorBody, let response else { return }
        let success = (200..<300).contains(response.statusCode)
        guard chunk.count <= (success ? limit : Self.errorBodyLimit) - data.count else {
            if success {
                fail(SyncError.responseTooLarge)
                dataTask.cancel()
            } else {
                // An oversized error body is ignored; the status still maps to a message.
                discardsErrorBody = true
                data.removeAll()
            }
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let failure {
            result.finish(throwing: failure)
        } else if let error {
            // Never echo the URL: a failing request still names the server and route.
            result.finish(throwing: SyncError.network((error as NSError).code))
        } else if let response {
            result.yield((data, response))
            result.finish()
        } else {
            result.finish(throwing: SyncError.invalidResponse)
        }
    }

    private func fail(_ error: Error) {
        if failure == nil { failure = error }
    }
}
