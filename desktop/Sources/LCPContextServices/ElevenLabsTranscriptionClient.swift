import CryptoKit
import Foundation
import LCPContextCore

/// A transcript returned by ElevenLabs before it is attached to a local
/// lecture record. The caller owns persistence and source identity.
public struct ElevenLabsTranscriptionResult: Equatable, Sendable {
    public let usesRecordingTiming: Bool
    public let languageCode: String
    public let duration: Double
    public let cues: [TranscriptCue]
    public let audioEvents: [TranscriptAudioEvent]
    /// Every spoken word with its (repaired) timing; empty for whole-recording text.
    public let words: [TranscriptWord]
    /// ElevenLabs' own ID for this transcription, when the response has one.
    public let transcriptionID: String?
    /// "words", "approximate" or "recording" (see `TranscriptRevision.timingSource`).
    public let timingSource: String

    public init(languageCode: String, duration: Double, cues: [TranscriptCue],
                audioEvents: [TranscriptAudioEvent] = [], usesRecordingTiming: Bool = false,
                words: [TranscriptWord] = [], transcriptionID: String? = nil, timingSource: String? = nil) {
        self.usesRecordingTiming = usesRecordingTiming
        self.languageCode = languageCode
        self.duration = duration
        self.cues = cues
        self.audioEvents = audioEvents
        self.words = words
        self.transcriptionID = transcriptionID
        self.timingSource = timingSource ?? (usesRecordingTiming ? "recording" : "words")
    }
}

public enum ElevenLabsKeyCheck: Sendable {
    case accountVerified, accountReadRestricted
}

public enum ElevenLabsTranscriptionError: LocalizedError, Equatable, Sendable {
    case invalidAPIKey
    case invalidAudio
    case responseTooLarge
    case invalidResponse
    case malformedTranscript
    case invalidTranscriptID
    case emptyTranscript
    case http(Int)
    case network(Int)
    /// ElevenLabs accepted the connection but sent nothing back in time (twice).
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .invalidAPIKey:
            return "Enter an ElevenLabs API key without spaces or line breaks."
        case .invalidAudio:
            return "The selected lecture audio is unavailable or exceeds the local transcription limit."
        case .responseTooLarge:
            return "ElevenLabs returned a response that was too large for LCP to store safely."
        case .invalidResponse:
            return "LCP could not read the response from ElevenLabs."
        case .malformedTranscript:
            return "LCP could not find complete speech text or usable timed passages in this response."
        case .invalidTranscriptID:
            return "Enter the transcription ID provided by ElevenLabs."
        case .emptyTranscript:
            return "ElevenLabs returned no spoken transcript for this recording."
        case .http(401):
            return "ElevenLabs rejected the API key. Check the key and reconnect."
        case .http(403):
            return "ElevenLabs denied this request. Check the key permissions and account access."
        case .http(429):
            return "ElevenLabs is rate limiting requests. Try again later."
        case .http(let status):
            return "ElevenLabs returned HTTP \(status). Try again later."
        case .network:
            return "LCP could not reach ElevenLabs. Check the network and try again."
        case .timedOut:
            return "ElevenLabs took too long to answer. Long lectures can take several minutes; try again."
        }
    }
}

/// Bounded ElevenLabs Scribe access for a user-owned local library.
///
/// The key is supplied by the caller and is never written to a request body,
/// transcript payload, diagnostic, or library state. Audio is sent to
/// ElevenLabs for this operation and the parsed result is returned to LCP.
public struct ElevenLabsTranscriptionClient: Sendable {
    public static let defaultEndpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!
    public static let maximumAudioBytes: UInt64 = 512 * 1_024 * 1_024
    public static let maximumResponseBytes = 64 * 1_024 * 1_024

    /// Short requests (key checks, transcript retrieval): idle and total limits.
    public static let requestIdleTimeout: TimeInterval = 60
    public static let requestResourceTimeout: TimeInterval = 900
    /// A transcription upload: after the audio is sent, ElevenLabs sends nothing until the
    /// transcript is ready, so the idle limit must cover its processing time.
    public static let transcriptionIdleTimeout: TimeInterval = 600
    /// Upload plus processing. A 2-hour lecture at 96 kbps is about 86 MB.
    public static let transcriptionResourceTimeout: TimeInterval = 10_800

    private let apiKey: String
    private let endpoint: URL
    private let configuration: URLSessionConfiguration
    private let uploadConfiguration: URLSessionConfiguration
    private let retryDelay: Duration

    public init(apiKey: String, endpoint: URL = Self.defaultEndpoint,
                configuration: URLSessionConfiguration = .ephemeral, retryDelay: Duration = .seconds(5)) throws {
        self.apiKey = try Self.validateAPIKey(apiKey)
        guard Self.isSupportedEndpoint(endpoint) else {
            throw ElevenLabsTranscriptionError.invalidResponse
        }
        self.endpoint = endpoint
        let copy = configuration.copy() as! URLSessionConfiguration
        copy.httpShouldSetCookies = false
        copy.httpCookieStorage = nil
        copy.urlCredentialStorage = nil
        copy.urlCache = nil
        copy.httpAdditionalHeaders = nil
        copy.requestCachePolicy = .reloadIgnoringLocalCacheData
        copy.timeoutIntervalForRequest = Self.requestIdleTimeout
        copy.timeoutIntervalForResource = Self.requestResourceTimeout
        self.configuration = copy
        let upload = copy.copy() as! URLSessionConfiguration
        upload.timeoutIntervalForRequest = Self.transcriptionIdleTimeout
        upload.timeoutIntervalForResource = Self.transcriptionResourceTimeout
        uploadConfiguration = upload
        self.retryDelay = retryDelay
    }

    /// One automatic retry, after a short pause, for a timeout or a dropped connection only.
    /// HTTP responses (any status) are never retried: ElevenLabs answered.
    static func isRetryable(_ code: URLError.Code) -> Bool {
        [.timedOut, .networkConnectionLost].contains(code)
    }

    public static func validateAPIKey(_ value: String) throws -> String {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 16_384,
              key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw ElevenLabsTranscriptionError.invalidAPIKey
        }
        return key
    }

    /// Performs a credential-only request. No audio or class context is sent.
    @discardableResult
    public func checkConnection() async throws -> ElevenLabsKeyCheck {
        guard let url = URL(string: "https://api.elevenlabs.io/v1/user") else {
            throw ElevenLabsTranscriptionError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        let (body, response) = try await requestData(request)
        // Restricted transcription keys can authenticate while lacking the separate user_read scope.
        if [401, 403].contains(response.statusCode), body.count <= 16_384,
           let envelope = try? JSONDecoder().decode(KeyCheckError.self, from: body),
           envelope.detail.status == "missing_permissions", envelope.detail.message.contains("user_read") {
            return .accountReadRestricted
        }
        try Self.validateResponse(response, body: body)
        return .accountVerified
    }

    private struct KeyCheckError: Decodable {
        struct Detail: Decodable { let status: String; let message: String }
        let detail: Detail
    }

    public func transcribe(audioURL: URL, expectedSize: UInt64? = nil,
                           expectedSHA256: String? = nil) async throws -> ElevenLabsTranscriptionResult {
        let data = try await upload(audioURL: audioURL, expectedSize: expectedSize, expectedSHA256: expectedSHA256)
        return try Self.parse(data)
    }

    /// Retrieves an existing result without sending audio or requesting a new transcription.
    public func retrieveTranscript(id: String) async throws -> Data {
        let value = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard !value.isEmpty, value.utf8.count <= 256, value.unicodeScalars.allSatisfy(allowed.contains) else {
            throw ElevenLabsTranscriptionError.invalidTranscriptID
        }
        var request = URLRequest(url: endpoint.appendingPathComponent("transcripts").appendingPathComponent(value))
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        let (body, response) = try await requestData(request)
        try Self.validateResponse(response, body: body)
        return body
    }

    func upload(audioURL: URL, expectedSize: UInt64?, expectedSHA256: String?) async throws -> Data {
        let size = try Self.audioSize(audioURL)
        if let expectedSize, expectedSize != size { throw ElevenLabsTranscriptionError.invalidAudio }
        if let expectedSHA256, try Self.digest(audioURL, size: size) != expectedSHA256 {
            throw ElevenLabsTranscriptionError.invalidAudio
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LCP-ElevenLabs-\(UUID().uuidString)", isDirectory: true)
        let multipart = directory.appendingPathComponent("request.multipart", isDirectory: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        let boundary = "lcp-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        try Self.writeMultipart(audioURL: audioURL, size: size, boundary: boundary, to: multipart)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("\(try FileManager.default.attributesOfItem(atPath: multipart.path)[.size] as? NSNumber ?? 0)",
                         forHTTPHeaderField: "Content-Length")
        request.timeoutInterval = Self.transcriptionIdleTimeout

        var body = Data()
        var response: HTTPURLResponse?
        for attempt in 1...2 {
            do {
                let session = URLSession(configuration: uploadConfiguration, delegate: RejectHTTPRedirects(), delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                let result = try await session.upload(for: request, fromFile: multipart)
                guard let http = result.1 as? HTTPURLResponse else {
                    throw ElevenLabsTranscriptionError.invalidResponse
                }
                body = result.0
                response = http
                break
            } catch let error as ElevenLabsTranscriptionError {
                throw error
            } catch let error as URLError {
                if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
                if attempt == 1, Self.isRetryable(error.code) {
                    try await Task.sleep(for: retryDelay)
                    continue
                }
                throw error.code == .timedOut ? ElevenLabsTranscriptionError.timedOut
                    : ElevenLabsTranscriptionError.network(error.errorCode)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ElevenLabsTranscriptionError.network((error as NSError).code)
            }
        }
        guard let response else { throw ElevenLabsTranscriptionError.invalidResponse }
        if try Self.audioSize(audioURL) != size ||
            (expectedSHA256 != nil && (try Self.digest(audioURL, size: size)) != expectedSHA256) {
            throw ElevenLabsTranscriptionError.invalidAudio
        }
        try Self.validateResponse(response, body: body)
        return body
    }

    private func requestData(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let session = URLSession(configuration: configuration, delegate: RejectHTTPRedirects(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (body, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw ElevenLabsTranscriptionError.invalidResponse
            }
            return (body, http)
        } catch let error as ElevenLabsTranscriptionError {
            throw error
        } catch let error as URLError {
            throw error.code == .timedOut ? ElevenLabsTranscriptionError.timedOut
                : ElevenLabsTranscriptionError.network(error.errorCode)
        } catch {
            throw ElevenLabsTranscriptionError.network((error as NSError).code)
        }
    }

    private static func validateResponse(_ response: HTTPURLResponse, body: Data) throws {
        guard body.count <= maximumResponseBytes else { throw ElevenLabsTranscriptionError.responseTooLarge }
        guard (200..<300).contains(response.statusCode) else {
            throw ElevenLabsTranscriptionError.http(response.statusCode)
        }
    }

    private static func isSupportedEndpoint(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "api.elevenlabs.io",
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              components.query == nil, components.fragment == nil else { return false }
        return components.path == "/v1/speech-to-text"
    }

    private static func audioSize(_ url: URL) throws -> UInt64 {
        guard url.isFileURL, !url.path.isEmpty, !url.path.contains("\0") else {
            throw ElevenLabsTranscriptionError.invalidAudio
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let fileSize = values.fileSize, fileSize > 0,
              UInt64(fileSize) <= maximumAudioBytes else {
            throw ElevenLabsTranscriptionError.invalidAudio
        }
        return UInt64(fileSize)
    }

    private static func digest(_ url: URL, size: UInt64) throws -> String {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hasher = SHA256()
        var read: UInt64 = 0
        while read < size {
            let chunk = try input.read(upToCount: 1_024 * 1_024) ?? Data()
            guard !chunk.isEmpty, read + UInt64(chunk.count) <= size else {
                throw ElevenLabsTranscriptionError.invalidAudio
            }
            hasher.update(data: chunk)
            read += UInt64(chunk.count)
        }
        guard read == size else { throw ElevenLabsTranscriptionError.invalidAudio }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func writeMultipart(audioURL: URL, size: UInt64, boundary: String, to destination: URL) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil,
                                       attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        func append(_ value: Data) throws { try output.write(contentsOf: value) }
        func field(_ name: String, _ value: String) throws {
            try append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }

        try field("model_id", "scribe_v2")
        try field("diarize", "true")
        try field("timestamps_granularity", "word")
        let filename = audioURL.lastPathComponent.replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        try append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8))
        let input = try FileHandle(forReadingFrom: audioURL)
        defer { try? input.close() }
        var copied: UInt64 = 0
        while copied < size {
            let chunk = try input.read(upToCount: 1_024 * 1_024) ?? Data()
            guard !chunk.isEmpty, copied + UInt64(chunk.count) <= size else {
                throw ElevenLabsTranscriptionError.invalidAudio
            }
            try append(chunk)
            copied += UInt64(chunk.count)
        }
        try append(Data("\r\n--\(boundary)--\r\n".utf8))
    }

}
