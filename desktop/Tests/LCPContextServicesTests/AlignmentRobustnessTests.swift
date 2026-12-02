import AVFoundation
import CryptoKit
import XCTest
import LCPContextCore
@testable import LCPContextServices

/// Build 113: approximate alignment never traps, stays within the transcript's covered span,
/// copes with quiet distant audio, and older approximate revisions can be refined again.
/// Synthetic audio and fictional text only.
final class AlignmentRobustnessTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-align113-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    /// Fictional sentences of 6–14 words, `count` words in all.
    private func lectureText(words count: Int) -> String {
        let vocabulary = ["the", "heap", "keeps", "its", "smallest", "key", "at", "the", "root", "so", "we", "sift",
                          "down", "after", "removal", "and", "up", "after", "insert", "which", "takes", "log", "n", "time"]
        var sentences: [String] = []
        var written = 0, index = 0
        while written < count {
            let length = min(count - written, 6 + (index * 5) % 9)
            let words = (0..<length).map { vocabulary[(written + $0) % vocabulary.count] }
            let sentence = words.joined(separator: " ")
            sentences.append(sentence.prefix(1).uppercased() + sentence.dropFirst() + ".")
            written += length
            index += 1
        }
        return sentences.joined(separator: " ")
    }

    private func rates(_ cues: [TranscriptCue]) -> [Double] {
        cues.map { Double($0.text.split(separator: " ").count) / ($0.end - $0.start) }
    }

    private func checkInvariants(_ cues: [TranscriptCue], limit: Double, file: StaticString = #filePath, line: UInt = #line) {
        var previousStart = -1.0
        for cue in cues {
            XCTAssertTrue(cue.start.isFinite && cue.end.isFinite, file: file, line: line)
            XCTAssertGreaterThanOrEqual(cue.start, 0, file: file, line: line)
            XCTAssertGreaterThan(cue.end, cue.start, "No zero-length cue", file: file, line: line)
            XCTAssertLessThanOrEqual(cue.end, limit + 0.001, "Never past the covered span", file: file, line: line)
            XCTAssertGreaterThanOrEqual(cue.start, previousStart, file: file, line: line)
            XCTAssertFalse(cue.text.trimmingCharacters(in: .whitespaces).isEmpty, file: file, line: line)
            previousStart = cue.start
        }
    }

    // MARK: The crash

    func testSpeechBeyondTheCoveredSpanNoLongerTraps() {
        // The exact shape: a transcript covering 61 min of a 70-min recording whose speech
        // runs on, and a 90-min send limit on a 5-hour recording.
        let text = lectureText(words: 600)
        for (limit, speech) in [(3_660.0, [0.0...1_800.0, 1_830.0...3_650.0, 3_700.0...4_200.0]),
                                (5_400.0, [0.0...7_000.0, 7_100.0...18_000.0])] {
            let cues = ApproximateAlignment.align(text: text, speech: speech, duration: limit)
            XCTAssertFalse(cues.isEmpty)
            checkInvariants(cues, limit: limit)
            XCTAssertEqual(cues.map(\.text).joined(separator: " ").split(separator: " ").count, 600, "No word lost")
        }
    }

    @MainActor
    func testRefiningACoveredOrSendLimitedTranscriptStaysWithinItsSpan() throws {
        let root = directory.appendingPathComponent("Library", isDirectory: true)
        let repository = try ContextRepository(rootURL: root)
        let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        // Speech runs to the end of a 140 s file; the transcript covers only the first 61 s.
        let audio = try SyntheticAudio.write(to: recordings.appendingPathComponent("covered.caf"), [(140, .speech)])
        let bytes = try Data(contentsOf: audio)
        let course = ClassEnrollment(courseCode: "FICT 46", title: "Fictional Structures")
        let recording = LectureRecording(classID: course.id, filename: "covered.caf", sizeBytes: UInt64(bytes.count),
                                         sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                                         capturedAt: Date(), localAudioPath: audio.path)
        try repository.update { $0.classes = [course]; $0.recordings = [recording] }
        let whole = ElevenLabsTranscriptionResult(languageCode: "en", duration: 140,
                                                  cues: [TranscriptCue(start: 0, end: 140, text: lectureText(words: 150))], usesRecordingTiming: true)
        try LocalLectureTranscription(library: root, recording: recording)
            .save(.init(transcript: whole, responseHash: "covered", pendingHash: nil, coveredDuration: 61, coverageReason: .trailingSilence), in: repository)
        let outcome = try TranscriptRefinement(library: root, repository: repository).refine(recording.id)
        guard case .refined(let sections) = outcome, sections > 0 else { return XCTFail("Refined: \(outcome)") }
        let current = try XCTUnwrap(repository.state.transcriptRevisions.first { $0.id == repository.state.recordings[0].currentTranscriptRevisionID })
        checkInvariants(current.cues, limit: 61)
        XCTAssertEqual(current.coveredDuration, 61)
    }

    // MARK: Totality

    func testAlignNeverTrapsOnOddInputs() {
        let huge = lectureText(words: 12_000)
        let cases: [(String, [ClosedRange<Double>], Double)] = [
            ("", [0...10], 10),
            ("Okay.", [0...10], 10),
            ("One", [], 10),
            ("Some words here.", [0...10], 0),
            ("Some words here.", [0...10], .nan),
            ("Some words here.", [0...10], .infinity),
            ("Some words here.", [-5...(-1)], 10),
            ("Some words here.", [20...30], 10),
            ("Some words here.", [0...0, 5...5], 10),
            (huge, [0...2, 3...4], 5),
            (huge, [], 0.5),
            (lectureText(words: 40), [0...100], 100),
        ]
        for (text, speech, duration) in cases {
            let cues = ApproximateAlignment.align(text: text, speech: speech, duration: duration)
            if duration.isFinite && duration > 0 { checkInvariants(cues, limit: duration) } else { XCTAssertTrue(cues.isEmpty) }
        }
    }

    // MARK: Quiet, distant audio

    func testQuietDistantLectureKeepsPlausibleRates() throws {
        // 2 min of a loud lecturer, then 10 min of a distant one at 1/25 the level, over a constant
        // room floor: the loud part sets a raw-energy threshold the distant speech never reaches.
        let url = try SyntheticAudio.write(to: directory.appendingPathComponent("quiet.caf"),
                                           [(120, .speech), (600, .distantSpeech), (30, .silence)])
        let limit = 750.0
        let words = Int(720 * 2.8) // about 2.8 words a second of speech
        let text = lectureText(words: words)

        let raw = try ApproximateAlignment.rawSpeechTimeline(url: url)
        let rawSpeech = raw.reduce(0) { $0 + min($1.upperBound, limit) - min($1.lowerBound, limit) }
        XCTAssertLessThan(rawSpeech, 0.5 * 720, "Raw energy finds less than half the speech")
        let before = ApproximateAlignment.alignVersion1(text: text, speech: raw, duration: limit)
        let beforeRates = rates(before)
        let beforeIn = Double(beforeRates.filter { (1.2...4.5).contains($0) }.count) / Double(beforeRates.count)

        let after = try ApproximateAlignment.align(text: text, audio: url, limit: limit)
        checkInvariants(after, limit: limit)
        let afterRates = rates(after)
        let afterIn = Double(afterRates.filter { (1.2...4.5).contains($0) }.count) / Double(afterRates.count)
        func summary(_ cues: [TranscriptCue], _ rates: [Double]) -> String {
            let total = Double(max(1, rates.count))
            let fast: Double = Double(rates.filter { $0 > 6 }.count) / total * 100
            let within: Double = Double(rates.filter { (1.2...4.5).contains($0) }.count) / total * 100
            var span: Double = 0
            for cue in cues { span += cue.end - cue.start }
            let overall: Double = Double(words) / max(span, 0.001)
            return String(format: "%d cues, sections total %.1f min, %.1f words/s overall, %.0f%% faster than 6 words/s, %.0f%% within 1.2–4.5",
                          cues.count, span / 60, overall, fast, within)
        }
        print(String(format: "LCP alignment on quiet audio: raw energy found %.0f of 720 s of speech", rawSpeech))
        print("LCP alignment before (build 112): " + summary(before, beforeRates))
        print("LCP alignment after (build 113): " + summary(after, afterRates))
        XCTAssertGreaterThanOrEqual(afterIn, 0.9)
        XCTAssertTrue(after.allSatisfy { $0.end - $0.start >= 0.99 }, "Every cue lasts at least about a second")
        XCTAssertFalse(after.contains { $0.text.split(separator: " ").count <= 2 && after.count > 1 }, "Tiny sentences are merged")
        XCTAssertEqual(after.map(\.text).joined(separator: " ").split(separator: " ").count, words)
    }

    func testOneAndTwoWordSentencesJoinANeighbour() {
        let text = "Okay. So today we look at heaps again. Right. They keep the smallest key at the root. Good."
        let cues = ApproximateAlignment.align(text: text, speech: [0...60], duration: 60)
        XCTAssertEqual(cues.map(\.text), ["Okay. So today we look at heaps again. Right.", "They keep the smallest key at the root. Good."])
    }

    // MARK: Re-refining

    @MainActor
    func testOlderApproximateRevisionsAreRefinedAgainFromTheOriginalText() throws {
        let root = directory.appendingPathComponent("Library2", isDirectory: true)
        let repository = try ContextRepository(rootURL: root)
        let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        let audio = try SyntheticAudio.write(to: recordings.appendingPathComponent("lecture.caf"), [(60, .speech), (30, .silence), (60, .speech)])
        let bytes = try Data(contentsOf: audio)
        let course = ClassEnrollment(courseCode: "FICT 46", title: "Fictional Structures")
        let recording = LectureRecording(classID: course.id, filename: "lecture.caf", sizeBytes: UInt64(bytes.count),
                                         sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                                         capturedAt: Date(), localAudioPath: audio.path)
        try repository.update { $0.classes = [course]; $0.recordings = [recording] }
        let text = lectureText(words: 330)
        let whole = ElevenLabsTranscriptionResult(languageCode: "en", duration: 150, cues: [TranscriptCue(start: 0, end: 150, text: text)],
                                                  usesRecordingTiming: true)
        try LocalLectureTranscription(library: root, recording: recording)
            .save(.init(transcript: whole, responseHash: "original", pendingHash: nil), in: repository)
        let original = try XCTUnwrap(repository.state.transcriptRevisions.first)
        // A build 112 refinement: approximate, no alignment version, crammed sections.
        let crammed = ApproximateAlignment.alignVersion1(text: text, speech: [0...10], duration: 150)
        let payload = try repository.storePayload(JSONEncoder().encode(["schema_version": "1"]), mediaType: "application/json")
        let old = TranscriptRevision(recordingID: recording.id, acceptedJobID: original.acceptedJobID, content: payload, cues: crammed,
                                     duration: 150, usesRecordingTiming: false, timingSource: "approximate")
        try repository.update {
            $0.transcriptRevisions.append(old)
            $0.recordings[0].currentTranscriptRevisionID = old.id
        }

        let refinement = TranscriptRefinement(library: root, repository: repository)
        XCTAssertEqual(refinement.candidates().map(\.id), [recording.id])
        XCTAssertEqual(refinement.plan(recording.id)?.isReRefine, true)
        guard case .refined = try refinement.refine(recording.id) else { return XCTFail("Refined again") }
        let state = repository.state
        XCTAssertEqual(state.transcriptRevisions.count, 3, "Every earlier revision is kept")
        let current = try XCTUnwrap(state.transcriptRevisions.first { $0.id == state.recordings[0].currentTranscriptRevisionID })
        XCTAssertEqual(current.alignmentVersion, ApproximateAlignment.methodVersion)
        XCTAssertEqual(current.cues.map(\.text).joined(separator: " "), text, "From the original text")
        XCTAssertTrue(refinement.candidates().isEmpty)
        XCTAssertEqual(try refinement.refine(recording.id), .unchanged, "A no-op for the current version")
    }
}
