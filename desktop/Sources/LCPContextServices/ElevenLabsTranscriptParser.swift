import CoreFoundation
import Foundation
import LCPContextCore
import OSLog

extension ElevenLabsTranscriptionClient {
    private static let parserLog = Logger(subsystem: "org.lcp.Desktop", category: "Transcription")

    /// A timed cue always has an actual positive span. When Scribe supplies text
    /// with incomplete timing, its citation covers the entire verified recording.
    static func parse(_ data: Data, sourceDuration: Double? = nil) throws -> ElevenLabsTranscriptionResult {
        guard data.count <= maximumResponseBytes else { throw ElevenLabsTranscriptionError.responseTooLarge }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ElevenLabsTranscriptionError.malformedTranscript
        }
        let language = (object["language_code"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "en"
        let duration = sourceDuration ?? number(object["audio_duration_secs"]) ?? number(object["duration"])
        if let duration, !duration.isFinite || duration <= 0 { throw ElevenLabsTranscriptionError.invalidAudio }

        let tokens = object["words"] as? [Any] ?? []
        let entries = tokens.compactMap { $0 as? [String: Any] }
        let speech = entries.filter { !["spacing", "audio_event"].contains($0["type"] as? String ?? "word") }
        let annotations = entries.filter { $0["type"] as? String == "audio_event" }
            + (object["audio_events"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        let events = annotations.compactMap { entry -> TranscriptAudioEvent? in
            guard let cue = timedCue(entry, duration: duration) else { return nil }
            return TranscriptAudioEvent(start: cue.start, end: cue.end, text: cue.text)
        }.sorted { $0.start < $1.start }

        let transcriptionID = (object["transcription_id"] as? String).flatMap { $0.isEmpty || $0.utf8.count > 256 ? nil : $0 }
        // Word timing survives the small faults real responses have (overlapping speakers,
        // zero-length or untimed words, ends a little past the audio). Only when most words
        // have no usable timing does the lecture fall back to whole-recording text.
        if let words = repairedWords(speech, duration: duration), wordsCoverText(words, object["text"] as? String) {
            let cues = TranscriptSections.group(words, duration: duration)
            if !cues.isEmpty {
                let last = max(cues.lazy.map(\.end).max() ?? 0, events.lazy.map(\.end).max() ?? 0)
                return ElevenLabsTranscriptionResult(languageCode: language, duration: duration ?? last,
                                                     cues: cues, audioEvents: events, words: words,
                                                     transcriptionID: transcriptionID, timingSource: "words")
            }
        }
        if let cues = orderedCues(object["segments"] as? [[String: Any]], duration: duration) {
            let last = max(cues.lazy.map(\.end).max() ?? 0, events.lazy.map(\.end).max() ?? 0)
            return ElevenLabsTranscriptionResult(languageCode: language, duration: duration ?? last,
                                                 cues: cues, audioEvents: events, transcriptionID: transcriptionID)
        }
        if !tokens.isEmpty && entries.count == tokens.count && speech.isEmpty {
            throw ElevenLabsTranscriptionError.emptyTranscript
        }
        guard let text = object["text"] as? String else { throw ElevenLabsTranscriptionError.malformedTranscript }
        let fullText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullText.isEmpty else { throw ElevenLabsTranscriptionError.emptyTranscript }
        guard let duration else { throw ElevenLabsTranscriptionError.malformedTranscript }
        guard fullText.utf8.count <= 16 * 1_024 * 1_024 else { throw ElevenLabsTranscriptionError.responseTooLarge }
        parserLog.notice("Using whole-recording text for a response with incomplete timing. Word entries: \(tokens.count, privacy: .public).")
        return ElevenLabsTranscriptionResult(languageCode: language, duration: duration,
                                             cues: recordingPassages(fullText, duration: duration),
                                             audioEvents: events, usesRecordingTiming: true,
                                             transcriptionID: transcriptionID, timingSource: "recording")
    }

    /// Never lose speech: a word list that covers clearly less than the response's full text
    /// (by non-space characters) yields to the whole-recording text.
    static func wordsCoverText(_ words: [TranscriptWord], _ text: String?) -> Bool {
        guard let text else { return true }
        func letters(_ value: String) -> Int { value.unicodeScalars.lazy.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count }
        let total = letters(text)
        guard total > 0 else { return true }
        let covered = words.reduce(0) { $0 + letters($1.text) }
        if covered * 10 < total * 9 {
            parserLog.notice("Word list covers \(covered, privacy: .public) of \(total, privacy: .public) text characters; using whole-recording text.")
            return false
        }
        return true
    }

    /// The speech words in response order with usable, non-decreasing times; nil when most
    /// words have no usable timing (then the lecture uses whole-recording text).
    ///
    /// Words stay in the order the service wrote them, so overlapping speakers don't interleave
    /// mid-sentence; a start earlier than the previous word's is raised to it. A negative or
    /// missing start takes the previous word's end; a missing or inverted end makes the word
    /// zero-length (it then joins its neighbours' section). Ends are clamped to the duration.
    static func repairedWords(_ items: [[String: Any]], duration: Double?) -> [TranscriptWord]? {
        guard !items.isEmpty, items.count <= 400_000 else { return nil }
        var words: [TranscriptWord] = []
        var usable = 0, faulty = 0, speechCount = 0
        var previousStart = 0.0, previousEnd = 0.0
        let limit = duration ?? .greatestFiniteMagnitude
        for item in items {
            let type = item["type"] as? String
            guard type == nil || type == "word" || type == "punctuation" else { continue }
            guard let raw = item["text"] as? String else { continue }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.utf8.count <= 4_096 else { continue }
            // Punctuation on its own belongs to the previous word.
            if text.unicodeScalars.allSatisfy(CharacterSet.punctuationCharacters.contains), let last = words.indices.last {
                words[last].text += text
                continue
            }
            speechCount += 1
            let start = number(item["start"]), end = number(item["end"])
            let isUsable = start.map { $0 >= -0.5 } == true && end != nil && end! >= start! && end! > 0
            if isUsable { usable += 1 }
            if !isUsable || start! < 0 || end! <= start! || end! > limit + 0.5 { faulty += 1 }
            var wordStart = (start.flatMap { $0 >= 0 ? $0 : nil }) ?? previousEnd
            if !isUsable { wordStart = previousEnd }
            wordStart = min(max(wordStart, previousStart), limit)
            var wordEnd = isUsable ? min(end!, limit) : wordStart
            wordEnd = max(wordEnd, wordStart)
            let speaker = (item["speaker_id"] as? String ?? item["speaker"] as? String).flatMap { $0.utf8.count <= 256 ? $0 : nil }
            words.append(TranscriptWord(text: text, start: wordStart, end: wordEnd, speaker: speaker))
            previousStart = wordStart
            previousEnd = max(previousEnd, wordEnd)
        }
        guard speechCount > 0, usable * 2 > speechCount else {
            if speechCount > 0 {
                parserLog.notice("Word timing unusable for \(speechCount - usable, privacy: .public) of \(speechCount, privacy: .public) words; using whole-recording text.")
            }
            return nil
        }
        if faulty > 0 {
            parserLog.notice("Repaired timing for \(faulty, privacy: .public) of \(speechCount, privacy: .public) words.")
        }
        return words
    }

    private static func orderedCues(_ items: [[String: Any]]?, duration: Double?) -> [TranscriptCue]? {
        guard let items, !items.isEmpty, items.count <= 100_000 else { return nil }
        var cues: [TranscriptCue] = []
        for item in items {
            let type = item["type"] as? String
            guard type == nil || type == "word" || type == "punctuation" else { return nil }
            // Untimed punctuation can share the preceding word's span, without
            // assigning a new speech interval to the punctuation itself.
            if let raw = item["text"] as? String, !raw.isEmpty, raw.utf8.count <= 128,
               raw.unicodeScalars.allSatisfy(CharacterSet.punctuationCharacters.contains),
               let last = cues.indices.last, timedCue(item, duration: duration) == nil,
               cues[last].text.utf8.count + raw.utf8.count <= 65_536 {
                cues[last].text += raw
                continue
            }
            guard let cue = timedCue(item, duration: duration),
                  cue.start >= (cues.last?.start ?? 0) else { return nil }
            cues.append(cue)
        }
        return cues.isEmpty ? nil : cues
    }

    private static func timedCue(_ item: [String: Any], duration: Double?) -> TranscriptCue? {
        guard let start = number(item["start"]), let end = number(item["end"]),
              start >= 0, end > start, duration.map({ end <= $0 }) ?? true,
              let raw = item["text"] as? String else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 65_536 else { return nil }
        let speaker = item["speaker_id"] as? String ?? item["speaker"] as? String
        return TranscriptCue(start: start, end: end, text: text, speaker: speaker)
    }

    private static func number(_ value: Any?) -> Double? {
        let result: Double?
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            result = number.doubleValue
        } else { result = (value as? String).flatMap(Double.init) }
        return result?.isFinite == true ? result : nil
    }

    /// Preserve every scalar and use the same source range for every passage.
    /// Prefer whitespace for breaks. A long unbroken run still fits a citation.
    private static func recordingPassages(_ text: String, duration: Double) -> [TranscriptCue] {
        let scalars = text.unicodeScalars
        var passages: [TranscriptCue] = []
        var start = scalars.startIndex
        while start < scalars.endIndex {
            var cursor = start
            var lastBreak: String.UnicodeScalarView.Index?
            var bytes = 0
            while cursor < scalars.endIndex {
                let scalar = scalars[cursor]
                guard bytes + scalar.utf8.count <= 8_192 else { break }
                bytes += scalar.utf8.count
                scalars.formIndex(after: &cursor)
                if CharacterSet.whitespacesAndNewlines.contains(scalar) { lastBreak = cursor }
            }
            let end = cursor == scalars.endIndex ? cursor : (lastBreak ?? cursor)
            let passage = String(scalars[start..<end])
            if !passage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                passages.append(TranscriptCue(start: 0, end: duration, text: passage))
            }
            start = end
        }
        return passages
    }
}
