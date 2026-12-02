import AVFoundation
import XCTest
import LCPContextCore
@testable import LCPContextServices

/// Quiet lectures get a volume-normalized temporary copy before transcription (a dynamic
/// normalizer like ffmpeg's dynaudnorm, after an 80 Hz high-pass). The original never changes.
/// All audio here is synthetic.
final class VolumeNormalizationTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-normalize-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testHealthyAudioIsLeftAlone() throws {
        let url = try SyntheticAudio.write(to: directory.appendingPathComponent("healthy.caf"), [(120, .speech)], sampleRate: 16_000)
        let analysis = try TrailingSilenceDetector.analyze(url: url)
        XCTAssertGreaterThan(analysis.soundLevelDBFS, VolumeNormalizer.healthyDBFS)
        XCTAssertFalse(analysis.needsNormalization)
    }

    func testQuietAudioIsNormalizedIntoATemporaryCopyAndTheOriginalNeverChanges() throws {
        let library = directory.appendingPathComponent("Library/Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let original = try SyntheticAudio.write(to: library.appendingPathComponent("quiet.caf"), [(120, .speech)],
                                                gain: 0.03, sampleRate: 16_000)
        let before = try SyntheticAudio.sha256(original)
        let modified = try FileManager.default.attributesOfItem(atPath: original.path)[.modificationDate] as? Date
        let analysis = try TrailingSilenceDetector.analyze(url: original)
        XCTAssertLessThan(analysis.soundLevelDBFS, -40)
        XCTAssertTrue(analysis.needsNormalization)

        let copy = try VolumeNormalizer.makeNormalizedCopy(of: original, until: nil)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        XCTAssertFalse(copy.path.hasPrefix(directory.appendingPathComponent("Library").path))
        XCTAssertEqual(copy.pathExtension, "m4a")
        let output = try AVAudioFile(forReading: copy)
        XCTAssertEqual(output.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(output.duration, 120, accuracy: 1)
        let louder = try TrailingSilenceDetector.analyze(url: copy)
        XCTAssertGreaterThan(louder.soundLevelDBFS, analysis.soundLevelDBFS + 15, "Quiet in, normalized out")
        XCTAssertLessThan(louder.soundLevelDBFS, -3, "No clipping-level output")

        XCTAssertEqual(try SyntheticAudio.sha256(original), before, "Original bytes and SHA-256 unchanged")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: original.path)[.modificationDate] as? Date, modified)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.path), ["quiet.caf"])
    }

    func testNormalizedCopyStopsAtTheTrimPointForNewFormatRecordings() throws {
        let url = try SyntheticAudio.write(to: directory.appendingPathComponent("trim.caf"), [(240, .speech), (660, .silence)],
                                           gain: 0.03, sampleRate: 48_000)
        let analysis = try TrailingSilenceDetector.analyze(url: url)
        let end = try XCTUnwrap(analysis.trimEnd)
        XCTAssertTrue(analysis.needsNormalization, "Trailing silence doesn't count toward the level")
        let copy = try VolumeNormalizer.makeNormalizedCopy(of: url, until: end)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        let output = try AVAudioFile(forReading: copy)
        XCTAssertEqual(output.fileFormat.sampleRate, 48_000)
        XCTAssertEqual(output.duration, end, accuracy: 1)
    }

    func testHighPassRemovesRumbleAndKeepsSpeechFrequencies() {
        let rate = 16_000.0
        func tone(_ hz: Double) -> [Float] { (0..<Int(rate * 2)).map { Float(0.5 * sin(2 * .pi * hz * Double($0) / rate)) } }
        func level(_ samples: [Float]) -> Float {
            let tail = samples.suffix(samples.count / 2)
            return 10 * log10(tail.reduce(0) { $0 + $1 * $1 } / Float(tail.count))
        }
        let rumble = tone(30), voice = tone(1_000)
        XCTAssertLessThan(level(VolumeNormalizer.highPassed(rumble, sampleRate: rate)), level(rumble) - 12)
        XCTAssertEqual(level(VolumeNormalizer.highPassed(voice, sampleRate: rate)), level(voice), accuracy: 0.5)
    }

    // MARK: Transcription path

    @MainActor
    func testTranscriptionSendsANormalizedCopyOnlyWhenQuietAndRecordsIt() async throws {
        for (name, gain, expected) in [("quiet", Float(0.03), true), ("healthy", Float(1), false)] {
            let library = directory.appendingPathComponent("Library-\(name)", isDirectory: true)
            let repository = try ContextRepository(rootURL: library)
            let recordings = library.appendingPathComponent("Recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
            let audio = try SyntheticAudio.write(to: recordings.appendingPathComponent("lecture.caf"), [(90, .speech)],
                                                 gain: gain, sampleRate: 16_000)
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? NSNumber).uint64Value
            let digest = try SyntheticAudio.sha256(audio)
            let course = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
            let recording = LectureRecording(classID: course.id, filename: "lecture.caf", sizeBytes: size, sha256: digest,
                                             capturedAt: Date(), localAudioPath: audio.path)
            try repository.update { $0.classes = [course]; $0.recordings = [recording] }

            NormalizeFixtureProtocol.uploads = []
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [NormalizeFixtureProtocol.self]
            let work = LocalLectureTranscription(library: library, recording: recording)
            let prepared = try await work.prepare(source: .recording) {
                try ElevenLabsTranscriptionClient(apiKey: "fixture-key", configuration: configuration)
            }
            XCTAssertEqual(prepared.volumeNormalized, expected, name)
            XCTAssertEqual(NormalizeFixtureProtocol.uploads.count, 1)
            XCTAssertEqual(NormalizeFixtureProtocol.uploads.first?.contains("filename=\"normalized.m4a\""), expected,
                           "\(name): the normalized copy is uploaded only for quiet audio")
            XCTAssertEqual(NormalizeFixtureProtocol.uploads.first?.contains("filename=\"lecture.caf\""), !expected)
            try work.save(prepared, in: repository)
            XCTAssertEqual(repository.state.transcriptRevisions.first?.volumeNormalized, expected, name)
            XCTAssertEqual(try SyntheticAudio.sha256(audio), digest, "\(name): the original never changes")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: recordings.path), ["lecture.caf"])
        }
    }
}

private final class NormalizeFixtureProtocol: URLProtocol {
    /// The multipart headers of each upload (the part before the audio bytes).
    nonisolated(unsafe) static var uploads: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable { let read = stream.read(&buffer, maxLength: buffer.count); if read <= 0 { break }; body.append(buffer, count: read) }
            stream.close()
        } else if let data = request.httpBody { body = data }
        let headers = body.prefix(4_096)
        Self.uploads.append(String(decoding: headers, as: UTF8.self))
        let response = ["language_code": "en", "audio_duration_secs": 90,
                        "words": [["type": "word", "start": 1.0, "end": 1.5, "text": "Fictional", "speaker_id": "speaker_0"]]] as [String: Any]
        let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: response)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
