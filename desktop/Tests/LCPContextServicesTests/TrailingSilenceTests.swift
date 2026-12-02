import AVFoundation
import CryptoKit
import Foundation
import XCTest
import LCPContextCore
@testable import LCPContextServices

/// Recordings left running after class: find where the sound ends and send only that part
/// (plus a margin) to ElevenLabs. All audio here is synthetic.
final class TrailingSilenceTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-silence-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Detection

    func testSpeechThenLongSilenceIsTrimmedWithATwoMinuteMargin() throws {
        let url = try SyntheticAudio.write(to: directory.appendingPathComponent("a.caf"),
                                           [(300, .speech), (1_800, .silence)])
        let analysis = try TrailingSilenceDetector.analyze(url: url)
        XCTAssertEqual(analysis.duration, 2_100, accuracy: 1)
        let end = try XCTUnwrap(analysis.soundEnd)
        XCTAssertEqual(end, 300, accuracy: 3)
        XCTAssertEqual(try XCTUnwrap(analysis.trimEnd), end + 120, accuracy: 0.5)
        XCTAssertEqual(analysis.sendDuration, end + 120, accuracy: 0.5)
        XCTAssertTrue(analysis.foundEnd)
    }

    func testRoomNoiseDuringClassCountsAsClassThenSilenceIsTrimmed() throws {
        let url = try SyntheticAudio.write(to: directory.appendingPathComponent("b.caf"),
                                           [(120, .speech), (60, .roomNoise), (120, .speech), (60, .roomNoise), (1_500, .silence)])
        let analysis = try TrailingSilenceDetector.analyze(url: url)
        XCTAssertEqual(try XCTUnwrap(analysis.soundEnd), 360, accuracy: 3)
        XCTAssertNotNil(analysis.trimEnd)
    }

    func testCalibratesToTheRecordingNotAFixedLevel() throws {
        // A quiet room: the whole recording is 20 dB lower, and the end is still found.
        let url = try SyntheticAudio.write(to: directory.appendingPathComponent("c.caf"),
                                           [(300, .speech), (1_200, .silence)], gain: 0.1)
        let analysis = try TrailingSilenceDetector.analyze(url: url)
        XCTAssertEqual(try XCTUnwrap(analysis.soundEnd), 300, accuracy: 3)
        XCTAssertNotNil(analysis.trimEnd)
    }

    func testALectureWithLittleSilenceStillHasAClearEnd() throws {
        // 12 minutes of class and 1 minute of quiet: under 10% of the recording is silent.
        let url = try SyntheticAudio.write(to: directory.appendingPathComponent("g.caf"), [(720, .speech), (60, .silence)])
        let analysis = try TrailingSilenceDetector.analyze(url: url)
        XCTAssertTrue(analysis.foundEnd, "A normal lecture isn't flagged as having no clear end")
        XCTAssertEqual(try XCTUnwrap(analysis.soundEnd), 720, accuracy: 3)
        XCTAssertNil(analysis.trimEnd)
    }

    func testNoClearEndSendsTheFullFile() throws {
        let url = try SyntheticAudio.write(to: directory.appendingPathComponent("d.caf"), [(1_500, .roomNoise)])
        let analysis = try TrailingSilenceDetector.analyze(url: url)
        XCTAssertNil(analysis.soundEnd)
        XCTAssertFalse(analysis.foundEnd)
        XCTAssertNil(analysis.trimEnd)
        XCTAssertEqual(analysis.sendDuration, analysis.duration, accuracy: 0.01)
    }

    func testShortTrailingSilenceAndShortFilesAreNotTrimmed() throws {
        let short = try SyntheticAudio.write(to: directory.appendingPathComponent("e.caf"), [(40, .speech), (30, .silence)])
        XCTAssertNil(try TrailingSilenceDetector.analyze(url: short).trimEnd)
        let nineMinutes = try SyntheticAudio.write(to: directory.appendingPathComponent("f.caf"), [(300, .speech), (540, .silence)])
        let analysis = try TrailingSilenceDetector.analyze(url: nineMinutes)
        XCTAssertEqual(try XCTUnwrap(analysis.soundEnd), 300, accuracy: 3)
        XCTAssertNil(analysis.trimEnd, "Under 10 minutes of trailing silence: send the original")
    }

    // MARK: Trimmed copy

    func testTrimmedCopyIsOutsideTheLibraryAndTheOriginalNeverChanges() async throws {
        let library = directory.appendingPathComponent("Library/Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let original = try SyntheticAudio.write(to: library.appendingPathComponent("lecture.caf"), [(300, .speech), (1_200, .silence)])
        let before = try SyntheticAudio.sha256(original)
        let attributes = try FileManager.default.attributesOfItem(atPath: original.path)

        let copy = try await TrailingSilenceDetector.makeTrimmedCopy(of: original, until: 420)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        XCTAssertFalse(copy.path.hasPrefix(library.path))
        XCTAssertEqual(copy.pathExtension, "m4a")
        let duration = try AVAudioFile(forReading: copy).duration
        XCTAssertEqual(duration, 420, accuracy: 1.5)

        XCTAssertEqual(try SyntheticAudio.sha256(original), before)
        let after = try FileManager.default.attributesOfItem(atPath: original.path)
        XCTAssertEqual(after[.modificationDate] as? Date, attributes[.modificationDate] as? Date)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.path), ["lecture.caf"])
    }

    // MARK: Transcription path

    @MainActor
    func testLocalTranscriptionSendsTheTrimmedCopyAndRecordsCoverage() async throws {
        let library = directory.appendingPathComponent("Library", isDirectory: true)
        let repository = try ContextRepository(rootURL: library)
        let recordings = library.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        let audio = try SyntheticAudio.write(to: recordings.appendingPathComponent("lecture.caf"), [(300, .speech), (1_500, .silence)])
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? NSNumber).uint64Value
        let digest = try SyntheticAudio.sha256(audio)
        let course = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        let recording = LectureRecording(classID: course.id, filename: "lecture.caf", sizeBytes: size, sha256: digest,
                                         capturedAt: Date(), localAudioPath: audio.path)
        try repository.update { $0.classes = [course]; $0.recordings = [recording] }

        TrimFixtureProtocol.uploadedBytes = 0
        TrimFixtureProtocol.response = ["language_code": "en", "audio_duration_secs": 420,
                                        "words": [["type": "word", "start": 1.0, "end": 1.5, "text": "Fictional", "speaker_id": "speaker_0"]]]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TrimFixtureProtocol.self]
        let work = LocalLectureTranscription(library: library, recording: recording)
        let prepared = try await work.prepare(source: .recording) {
            try ElevenLabsTranscriptionClient(apiKey: "fixture-key", configuration: configuration)
        }
        XCTAssertEqual(try XCTUnwrap(prepared.coveredDuration), 420, accuracy: 4)
        XCTAssertGreaterThan(TrimFixtureProtocol.uploadedBytes, 0)
        XCTAssertLessThan(TrimFixtureProtocol.uploadedBytes, Int(size), "Only the trimmed copy is uploaded")
        try work.save(prepared, in: repository)
        let revision = try XCTUnwrap(repository.state.transcriptRevisions.first)
        XCTAssertEqual(try XCTUnwrap(revision.coveredDuration), 420, accuracy: 4)
        XCTAssertEqual(revision.duration, 1_800, accuracy: 1)
        XCTAssertEqual(revision.cues.first?.start, 1.0)
        XCTAssertEqual(try SyntheticAudio.sha256(audio), digest, "The original audio never changes")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: recordings.path), ["lecture.caf"])
    }
}

/// Synthetic lecture audio: speech-like bursts, steady room noise, or near-silence.
enum SyntheticAudio {
    /// distantSpeech: a lecturer far from the microphone, 1/33 the level of `speech`, over the quiet room floor.
    enum Kind { case speech, roomNoise, silence, distantSpeech }
    @discardableResult
    static func write(to url: URL, _ segments: [(seconds: Double, kind: Kind)], gain: Float = 1,
                      sampleRate: Double = 8_000) throws -> URL {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var generator = SystemRandomNumberGenerator()
        var time = 0.0
        for segment in segments {
            var remaining = Int(segment.seconds * sampleRate)
            while remaining > 0 {
                let count = min(remaining, Int(sampleRate) * 10)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
                buffer.frameLength = AVAudioFrameCount(count)
                let samples = buffer.floatChannelData![0]
                for index in 0..<count {
                    let t = time + Double(index) / sampleRate
                    let noise = Float.random(in: -1...1, using: &generator)
                    let value: Float
                    switch segment.kind {
                    case .speech:
                        // Syllables: 250 ms on, 120 ms off, with a little room noise underneath.
                        let on = t.truncatingRemainder(dividingBy: 0.37) < 0.25
                        value = (on ? 0.3 * Float(sin(2 * .pi * 220 * t)) : 0) + 0.01 * noise
                    case .roomNoise: value = 0.02 * noise
                    case .silence: value = 0.0005 * noise
                    case .distantSpeech:
                        let on = t.truncatingRemainder(dividingBy: 0.37) < 0.25
                        value = (on ? 0.009 * Float(sin(2 * .pi * 220 * t)) : 0) + 0.0005 * noise
                    }
                    samples[index] = value * gain
                }
                try file.write(from: buffer)
                time += Double(count) / sampleRate
                remaining -= count
            }
        }
        return url
    }

    static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }
}

extension AVAudioFile {
    var duration: TimeInterval { Double(length) / fileFormat.sampleRate }
}

private final class TrimFixtureProtocol: URLProtocol {
    nonisolated(unsafe) static var response: [String: Any] = [:]
    nonisolated(unsafe) static var uploadedBytes = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var total = 0
            while stream.hasBytesAvailable { let read = stream.read(&buffer, maxLength: buffer.count); if read <= 0 { break }; total += read }
            stream.close()
            Self.uploadedBytes = total
        } else if let body = request.httpBody {
            Self.uploadedBytes = body.count
        }
        let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: Self.response)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
