import AVFoundation
import CryptoKit
import XCTest
import LCPContextCore
@testable import LCPContextServices

/// Build 112: ElevenLabs word timings survive real-world responses and become sentence-level
/// sections. Fixtures follow the documented scribe_v2 response shape (words with text, start,
/// end, type word/spacing/audio_event, speaker_id, logprob). All fictional.
final class TranscriptSectionsTests: XCTestCase {
    // MARK: Fixture builder

    /// A scribe_v2-style response. `words` are (text, start, end, speaker); nil times are untimed.
    private func response(_ words: [(String, Double?, Double?, String)], events: [(String, Double, Double)] = [],
                          transcriptionID: String? = "fixture-transcription-id", duration: Double? = nil) -> Data {
        var items: [[String: Any]] = []
        for (index, word) in words.enumerated() {
            var item: [String: Any] = ["text": word.0, "type": "word", "speaker_id": word.3, "logprob": -0.05]
            if let start = word.1 { item["start"] = start }
            if let end = word.2 { item["end"] = end }
            items.append(item)
            if index < words.count - 1, let end = word.2 {
                items.append(["text": " ", "type": "spacing", "start": end, "end": end, "speaker_id": word.3])
            }
        }
        for event in events {
            items.append(["text": event.0, "type": "audio_event", "start": event.1, "end": event.2, "speaker_id": "speaker_0"])
        }
        var object: [String: Any] = ["language_code": "en", "language_probability": 0.98,
                                     "text": words.map(\.0).joined(separator: " "), "words": items]
        if let transcriptionID { object["transcription_id"] = transcriptionID }
        if let duration { object["audio_duration_secs"] = duration }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    /// Evenly timed words for a sentence, starting at `start`, 0.4 s each.
    private func sentence(_ text: String, at start: Double, speaker: String = "speaker_0", step: Double = 0.4) -> [(String, Double?, Double?, String)] {
        text.split(separator: " ").enumerated().map { index, word in
            (String(word), start + Double(index) * step, start + Double(index) * step + step * 0.9, speaker)
        }
    }

    // MARK: Timing survives real responses

    func testInterleavedSpeakersOverlapsZeroLengthAndUntimedWordsKeepTiming() throws {
        var words = sentence("Good morning, everyone, and welcome back to fictional data structures.", at: 1.0)
        // The second speaker's first word starts before the first speaker's last word: diarization overlap.
        words += sentence("Is the quiz on heaps?", at: 4.5, speaker: "speaker_1")
        // Zero-length words, a negative start and an untimed word.
        words += [("Yes,", 7.0, 7.0, "speaker_0"), ("it", -0.2, 7.3, "speaker_0"), ("is", nil, nil, "speaker_0")]
        words += sentence("Bring a pencil and your notes.", at: 7.6)
        // The last word ends a little past the measured duration.
        words += [("Thanks.", 10.0, 10.08, "speaker_0")]
        let result = try ElevenLabsTranscriptionClient.parse(response(words, events: [("(laughter)", 6.0, 6.5)]), sourceDuration: 10.05)

        XCTAssertFalse(result.usesRecordingTiming, "One out-of-order word no longer discards the lecture's timing")
        XCTAssertEqual(result.cues.map(\.text), [
            "Good morning, everyone, and welcome back to fictional data structures.",
            "Is the quiz on heaps?",
            "Yes, it is Bring a pencil and your notes.",
            "Thanks.",
        ].map { $0 })
        XCTAssertEqual(result.cues.map(\.speaker), ["speaker_0", "speaker_1", "speaker_0", "speaker_0"])
        var previousStart = -1.0
        for cue in result.cues {
            XCTAssertGreaterThan(cue.end, cue.start, "No zero-length cue")
            XCTAssertGreaterThanOrEqual(cue.start, previousStart, "Cues are in order")
            XCTAssertGreaterThanOrEqual(cue.start, 0)
            XCTAssertLessThanOrEqual(cue.end, 10.05, "Ends are clamped to the duration")
            previousStart = cue.start
        }
        XCTAssertEqual(result.audioEvents.map(\.text), ["(laughter)"])
        XCTAssertEqual(result.transcriptionID, "fixture-transcription-id")
        XCTAssertEqual(result.words.count, words.count, "Every speech word is kept in the word list")
        XCTAssertEqual(result.timingSource, "words")
    }

    func testSentencesSplitAtSentenceEndingPunctuation() throws {
        let words = sentence("First we build the heap. Then we sift down? Yes! Done…", at: 0)
        let cues = try ElevenLabsTranscriptionClient.parse(response(words), sourceDuration: 60).cues
        XCTAssertEqual(cues.map(\.text), ["First we build the heap.", "Then we sift down?", "Yes!", "Done…"])
    }

    func testASpeakerChangeOrALongPauseStartsANewSection() throws {
        var words = sentence("so the root holds the minimum", at: 0)
        words += sentence("and the children are larger", at: 2.6, speaker: "speaker_1")
        words += sentence("after a long pause we continue", at: 7.0, speaker: "speaker_1")
        words += sentence("with a short gap", at: 10.8, speaker: "speaker_1")
        let cues = try ElevenLabsTranscriptionClient.parse(response(words), sourceDuration: 60).cues
        XCTAssertEqual(cues.map(\.text), ["so the root holds the minimum", "and the children are larger",
                                          "after a long pause we continue with a short gap"])
    }

    func testLongUnpunctuatedSpeechIsCappedAtThirtySecondsAndEightyWords() throws {
        // 200 words, 0.5 s apart, no punctuation, one speaker, no pauses: 100 seconds.
        let words = (0..<200).map { index in ("word\(index)", Double(index) * 0.5, Double(index) * 0.5 + 0.45, "speaker_0") }
        let cues = try ElevenLabsTranscriptionClient.parse(response(words.map { ($0.0, $0.1, $0.2, $0.3) }), sourceDuration: 120).cues
        XCTAssertGreaterThan(cues.count, 3)
        for cue in cues {
            XCTAssertLessThanOrEqual(cue.end - cue.start, 30.5)
            XCTAssertLessThanOrEqual(cue.text.split(separator: " ").count, 80)
        }
        XCTAssertEqual(cues.map { $0.text.split(separator: " ").count }.reduce(0, +), 200, "No word is lost")

        let dense = (0..<200).map { index in ("w\(index)", Double(index) * 0.1, Double(index) * 0.1 + 0.09, "speaker_0") }
        let denseCues = try ElevenLabsTranscriptionClient.parse(response(dense.map { ($0.0, $0.1, $0.2, $0.3) }), sourceDuration: 60).cues
        XCTAssertTrue(denseCues.allSatisfy { $0.text.split(separator: " ").count <= 80 })
    }

    func testWholeRecordingTextOnlyWhenTimingIsMostlyMissing() throws {
        let words = sentence("This fictional lecture covers binary heaps and priority queues in some detail today.", at: 0)
        // A few untimed words: timing kept.
        var some = words
        some[2].1 = nil; some[2].2 = nil
        some[5].1 = nil
        XCTAssertFalse(try ElevenLabsTranscriptionClient.parse(response(some), sourceDuration: 30).usesRecordingTiming)
        // Most words untimed: whole-recording text.
        let most = words.enumerated().map { index, word in index % 4 == 0 ? word : (word.0, nil, nil, word.3) }
        let fallback = try ElevenLabsTranscriptionClient.parse(response(most), sourceDuration: 30)
        XCTAssertTrue(fallback.usesRecordingTiming)
        XCTAssertTrue(fallback.cues.allSatisfy { $0.start == 0 && $0.end == 30 })
        XCTAssertEqual(fallback.timingSource, "recording")
    }

    // MARK: Word list in the payload

    @MainActor
    func testTheWordListAndTranscriptionIDAreStoredCompactly() async throws {
        // An hour of lecture at 150 words a minute, as ElevenLabs returns it.
        var words: [(String, Double?, Double?, String)] = []
        let vocabulary = ["the", "heap", "keeps", "its", "smallest", "key", "at", "root,", "which", "means", "insertion", "costs", "log", "n."]
        for index in 0..<9_000 {
            let start = Double(index) * 0.4
            words.append((vocabulary[index % vocabulary.count], start, start + 0.32, index % 300 < 270 ? "speaker_0" : "speaker_1"))
        }
        let data = response(words, duration: 3_600)
        let result = try ElevenLabsTranscriptionClient.parse(data, sourceDuration: 3_600)
        XCTAssertEqual(result.words.count, 9_000)
        let encoded = try TranscriptWordList(result.words).encoded()
        let perHour = encoded.count
        print("LCP word list bytes per hour (9,000 words): \(perHour)")
        XCTAssertLessThan(perHour, 300_000, "About a quarter of a megabyte per hour of lecture")
        let decoded = try TranscriptWordList.decode(encoded)
        XCTAssertEqual(decoded.words.count, 9_000)
        XCTAssertEqual(decoded.words[1].text, "heap")
        XCTAssertEqual(decoded.words[1].start, 0.4, accuracy: 0.0005)
        XCTAssertEqual(decoded.words[270].speaker, "speaker_1")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-words-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try ContextRepository(rootURL: root)
        let course = ClassEnrollment(courseCode: "FICT 46", title: "Fictional Structures")
        let recording = LectureRecording(classID: course.id, filename: "fictional.m4a", sizeBytes: 1,
                                         sha256: String(repeating: "a", count: 64), capturedAt: Date())
        try repository.update { $0.classes = [course]; $0.recordings = [recording] }
        let work = LocalLectureTranscription(library: root, recording: recording)
        try work.save(.init(transcript: result, responseHash: "fixture", pendingHash: nil), in: repository)
        let revision = try XCTUnwrap(repository.state.transcriptRevisions.first)
        XCTAssertEqual(revision.timingSource, "words")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: repository.payloadData(revision.content)) as? [String: Any])
        XCTAssertEqual(payload["transcription_id"] as? String, "fixture-transcription-id")
        XCTAssertNotNil(payload["words"])
        XCTAssertEqual(payload["schema_version"] as? Int, 1, "Older readers keep working: extra keys only")
        let rebuilt = try TranscriptWordList.fromPayload(repository.payloadData(revision.content))
        XCTAssertEqual(rebuilt?.words.count, 9_000)
    }

    // MARK: Approximate alignment

    func testApproximateAlignmentPlacesSentencesInTheSpeechRegions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-align-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = try SyntheticAudio.write(to: directory.appendingPathComponent("a.caf"),
                                             [(60, .speech), (30, .silence), (60, .speech), (20, .silence)])
        let speech = try ApproximateAlignment.speechTimeline(url: audio, limit: 170)
        XCTAssertEqual(speech.count, 2)
        XCTAssertEqual(speech[0].lowerBound, 0, accuracy: 2)
        XCTAssertEqual(speech[0].upperBound, 60, accuracy: 2)
        XCTAssertEqual(speech[1].lowerBound, 90, accuracy: 2)
        XCTAssertEqual(speech[1].upperBound, 150, accuracy: 2)

        // Four sentences of 75 words (about 2.5 words a second of speech): half the words belong to
        // each speech region. (Build 113 checks the rate; a few words over two minutes is implausible.)
        let text = (0..<4).map { index in (0..<75).map { "w\(index)x\($0)" }.joined(separator: " ") + "." }.joined(separator: " ")
        let cues = ApproximateAlignment.align(text: text, speech: speech, duration: 170)
        XCTAssertEqual(cues.map(\.text), ApproximateAlignment.sentences(in: text))
        XCTAssertEqual(cues.count, 4)
        var previousEnd = 0.0
        for cue in cues {
            XCTAssertGreaterThan(cue.end, cue.start)
            XCTAssertGreaterThanOrEqual(cue.start, previousEnd - 0.001, "In order, not overlapping")
            XCTAssertFalse(cue.start > 61 && cue.start < 89, "No section starts in the pause")
            previousEnd = cue.end
        }
        XCTAssertLessThan(cues[1].end, 62, "The first half of the words lands in the first speech region")
        XCTAssertGreaterThan(cues[2].start, 89)
        XCTAssertLessThanOrEqual(try XCTUnwrap(cues.last).end, 151)
    }

    // MARK: Refining existing transcripts

    @MainActor
    func testRefinementAddsAnApproximateRevisionKeepsTheOldOneAndIsIdempotent() throws {
        URLProtocol.registerClass(NoNetworkProtocol.self)
        defer { URLProtocol.unregisterClass(NoNetworkProtocol.self) }
        NoNetworkProtocol.requests = 0
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-refine-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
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
        // An existing whole-recording transcript, as builds before 112 saved them.
        let text = "The heap is a tree. Every parent is smaller than its children. We insert at the bottom and sift up. Removing the root swaps in the last leaf."
        let whole = ElevenLabsTranscriptionResult(languageCode: "en", duration: 150,
                                                  cues: [TranscriptCue(start: 0, end: 150, text: text)], usesRecordingTiming: true)
        try LocalLectureTranscription(library: root, recording: recording).save(.init(transcript: whole, responseHash: "old", pendingHash: nil), in: repository)
        let old = try XCTUnwrap(repository.state.transcriptRevisions.first)
        let retrieval = RetrievalService(repository: repository)
        let oldCitation = try XCTUnwrap(retrieval.search(ContextQuery(classIDs: [course.id], text: "heap")).results.first?.citation)
        XCTAssertEqual(oldCitation.revisionID, old.id)

        let refinement = TranscriptRefinement(library: root, repository: repository)
        XCTAssertEqual(refinement.candidates().map(\.id), [recording.id])
        XCTAssertEqual(try refinement.refine(recording.id), .refined(sections: 4))

        let state = repository.state
        XCTAssertEqual(state.transcriptRevisions.count, 2, "The old revision is kept")
        let current = try XCTUnwrap(state.transcriptRevisions.first { $0.id == state.recordings[0].currentTranscriptRevisionID })
        XCTAssertNotEqual(current.id, old.id)
        XCTAssertEqual(current.timingSource, "approximate")
        XCTAssertEqual(current.usesRecordingTiming, false)
        XCTAssertEqual(current.cues.count, 4)
        XCTAssertEqual(current.cues.map(\.text).joined(separator: " "), text, "Same text, finer sections")
        // The old citation still resolves, to the old revision's exact text.
        let passage = try retrieval.resolve(oldCitation)
        XCTAssertTrue(passage.text.contains("heap"))
        XCTAssertEqual(try retrieval.search(ContextQuery(classIDs: [course.id], text: "heap")).results.first?.citation.revisionID, current.id)

        let before = repository.state.revision
        XCTAssertEqual(try refinement.refine(recording.id), .unchanged)
        XCTAssertEqual(repository.state.revision, before, "Running it twice changes nothing")
        XCTAssertTrue(refinement.candidates().isEmpty)
        XCTAssertEqual(NoNetworkProtocol.requests, 0, "Nothing is sent over the network")
    }
}

private final class NoNetworkProtocol: URLProtocol {
    nonisolated(unsafe) static var requests = 0
    override class func canInit(with request: URLRequest) -> Bool { requests += 1; return false }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}
