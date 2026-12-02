import AVFoundation
import CryptoKit
import XCTest
import LCPContextCore
@testable import LCPContextServices
@testable import LCPDesktop

/// Refine Transcript Sections… from the app: the count that qualifies, a run, and the note in
/// the lecture detail. Fictional class, synthetic audio, nothing sent anywhere.
@MainActor
final class TranscriptRefineTests: XCTestCase {
    private var root: URL!

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        super.tearDown()
    }

    func testRefineFromTheAppSplitsAWholeRecordingTranscript() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-refine-app-\(UUID())")
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let course = ClassEnrollment(courseCode: "FICT 46", title: "Fictional Structures")
        model.mutate { $0.classes = [course] }
        let folder = model.rootURL.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent("lecture.caf")
        try writeSpeech(to: audio, pattern: [(40, true), (20, false), (40, true)])
        let bytes = try Data(contentsOf: audio)
        let recording = LectureRecording(classID: course.id, filename: "lecture.caf", sizeBytes: UInt64(bytes.count),
                                         sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                                         capturedAt: Date(), localAudioPath: audio.path)
        model.mutate { $0.recordings = [recording] }
        let repository = try XCTUnwrap(model.repository)
        let text = "Heaps keep order. Parents are small. We sift up after insert. We sift down after removal."
        let whole = ElevenLabsTranscriptionResult(languageCode: "en", duration: 100, cues: [TranscriptCue(start: 0, end: 100, text: text)],
                                                  usesRecordingTiming: true)
        try LocalLectureTranscription(library: model.rootURL, recording: recording)
            .save(.init(transcript: whole, responseHash: "old", pendingHash: nil), in: repository)
        model.refresh()
        let old = try XCTUnwrap(model.state.transcriptRevisions.first)
        XCTAssertEqual(TranscriptTimingNote.text(for: old), "Whole-recording transcript · Word timing unavailable")

        XCTAssertEqual(model.refinableTranscripts.map(\.id), [recording.id])
        XCTAssertTrue(model.canRefineSections(recording.id))
        let run = TranscriptRefineRun(model: model, recordingIDs: [recording.id])
        await run.start()
        XCTAssertEqual(run.items.map(\.status), [.refined(4)])
        XCTAssertTrue(model.refinableTranscripts.isEmpty)
        let current = try XCTUnwrap(model.state.transcriptRevisions.first { $0.id == model.state.recordings[0].currentTranscriptRevisionID })
        XCTAssertEqual(TranscriptTimingNote.text(for: current), "Section times are approximate")
        XCTAssertEqual(model.state.transcriptRevisions.count, 2)
        XCTAssertEqual(SettingsSection.transcriptSections.tab, .classes)
        XCTAssertEqual(SettingsSection.transcriptSections.controls, ["Refine Transcript Sections…"])
    }

    func testARunSkipsATranscriptItCannotPlaceAndContinues() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-refine-skip-\(UUID())")
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let course = ClassEnrollment(courseCode: "FICT 46", title: "Fictional Structures")
        model.mutate { $0.classes = [course] }
        let folder = model.rootURL.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let repository = try XCTUnwrap(model.repository)
        var ids: [UUID] = []
        for name in ["changed", "fine"] {
            let audio = folder.appendingPathComponent("\(name).caf")
            try writeSpeech(to: audio, pattern: [(60, true)])
            let bytes = try Data(contentsOf: audio)
            let recording = LectureRecording(classID: course.id, filename: "\(name).caf", sizeBytes: UInt64(bytes.count),
                                             sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                                             capturedAt: Date(), localAudioPath: audio.path)
            model.mutate { $0.recordings.append(recording) }
            let text = String(repeating: "We sift the fictional heap down after each removal today. ", count: 15)
            try LocalLectureTranscription(library: model.rootURL, recording: recording)
                .save(.init(transcript: ElevenLabsTranscriptionResult(languageCode: "en", duration: 60,
                                                                      cues: [TranscriptCue(start: 0, end: 60, text: text)], usesRecordingTiming: true),
                            responseHash: name, pendingHash: nil), in: repository)
            ids.append(recording.id)
        }
        // The first lecture's audio changed on disk after it was transcribed.
        try writeSpeech(to: folder.appendingPathComponent("changed.caf"), pattern: [(30, true)])
        model.refresh()

        let run = TranscriptRefineRun(model: model, recordingIDs: ids)
        await run.start()
        guard case .skipped(let reason) = run.items[0].status else { return XCTFail("Skipped: \(run.items[0].status)") }
        XCTAssertTrue(reason.hasPrefix("Skipped:"), reason)
        guard case .refined = run.items[1].status else { return XCTFail("The run continues: \(run.items[1].status)") }
        XCTAssertTrue(run.finished)
    }

    func testTheSheetCountsTranscriptsToReRefine() {
        XCTAssertEqual(TranscriptRefineSheet.qualifyText(total: 13, reRefine: 3), "13 transcripts qualify (3 to re-refine)")
        XCTAssertEqual(TranscriptRefineSheet.qualifyText(total: 1, reRefine: 0), "1 transcript qualifies")
        XCTAssertEqual(TranscriptRefineSheet.qualifyText(total: 2, reRefine: 0), "2 transcripts qualify")
    }

    private func writeSpeech(to url: URL, pattern: [(seconds: Int, speech: Bool)]) throws {
        let rate = 8_000.0
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate))!
        buffer.frameLength = buffer.frameCapacity
        for segment in pattern {
            for _ in 0..<segment.seconds {
                for index in 0..<Int(rate) {
                    let t = Double(index) / rate
                    let on = segment.speech && t.truncatingRemainder(dividingBy: 0.37) < 0.25
                    buffer.floatChannelData![0][index] = (on ? Float(0.3 * sin(2 * .pi * 220 * t)) : 0)
                        + (segment.speech ? 0.01 : 0.0005) * Float.random(in: -1...1)
                }
                try file.write(from: buffer)
            }
        }
    }
}
