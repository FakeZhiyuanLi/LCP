import Foundation
import LCPContextCore

/// Groups timed words into sentence-level sections for reading, search and citations.
public enum TranscriptSections {
    /// A pause longer than this between words starts a new section.
    public static let pauseSplit: TimeInterval = 1.5
    /// A section never runs longer than this…
    public static let maximumSeconds: TimeInterval = 30
    /// …or has more words than this.
    public static let maximumWords = 80

    /// Splits at sentence-ending punctuation, a speaker change, a long pause, or the length caps.
    /// Every section has text and a positive span; sections are in time order.
    public static func group(_ words: [TranscriptWord], duration: Double?) -> [TranscriptCue] {
        var cues: [TranscriptCue] = []
        var current: [TranscriptWord] = []

        func close() {
            guard let first = current.first else { return }
            let text = current.map(\.text).joined(separator: " ")
            var start = first.start
            var end = current.map(\.end).max() ?? first.end
            let speakers = Set(current.compactMap(\.speaker))
            let speaker = speakers.count == 1 ? speakers.first : nil
            current = []
            if end <= start {
                // Only zero-length words: join the previous section, or give it a short span.
                if let last = cues.indices.last {
                    cues[last].text += " " + text
                    return
                }
                let limit = duration ?? (start + 0.5)
                end = min(start + 0.5, limit)
                if end <= start { start = max(0, end - 0.5) }
                guard end > start else { return }
            }
            if let last = cues.last, start < last.start { start = last.start }
            cues.append(TranscriptCue(start: start, end: end, text: text, speaker: speaker))
        }

        for word in words {
            if let first = current.first, let last = current.last {
                let currentEnd = max(current.map(\.end).max() ?? last.end, last.start)
                let speakerChanged = word.speaker != nil && last.speaker != nil && word.speaker != last.speaker
                let paused = word.start - currentEnd > pauseSplit
                let tooLong = word.end - first.start > maximumSeconds || current.count >= maximumWords
                if speakerChanged || paused || tooLong { close() }
            }
            current.append(word)
            if endsSentence(word.text) { close() }
        }
        close()
        return cues
    }

    /// "end.", "end?", "end!", "end…", also with a closing quote or bracket.
    static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]»"))
        guard let last = trimmed.last else { return false }
        return ".?!…。？！".contains(last)
    }
}

/// A compact word list for a transcript payload: about 25 bytes a word. Times are whole
/// milliseconds; speakers are an index into a short table.
public struct TranscriptWordList: Equatable, Sendable {
    public let words: [TranscriptWord]

    public init(_ words: [TranscriptWord]) { self.words = words }

    struct Stored: Codable {
        /// Format version.
        var v: Int
        /// Speaker IDs.
        var s: [String]
        /// [start ms, length ms, speaker index or -1, text]
        var w: [Entry]
    }

    struct Entry: Codable {
        var start: Int, length: Int, speaker: Int, text: String

        init(start: Int, length: Int, speaker: Int, text: String) {
            self.start = start; self.length = length; self.speaker = speaker; self.text = text
        }
        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            start = try container.decode(Int.self); length = try container.decode(Int.self)
            speaker = try container.decode(Int.self); text = try container.decode(String.self)
        }
        func encode(to encoder: Encoder) throws {
            var container = encoder.unkeyedContainer()
            try container.encode(start); try container.encode(length); try container.encode(speaker); try container.encode(text)
        }
    }

    var stored: Stored {
        var speakers: [String] = []
        var index: [String: Int] = [:]
        let entries = words.map { word -> Entry in
            var speaker = -1
            if let id = word.speaker {
                if let known = index[id] { speaker = known } else { speaker = speakers.count; index[id] = speaker; speakers.append(id) }
            }
            let start = Int((word.start * 1_000).rounded())
            return Entry(start: start, length: max(0, Int((word.end * 1_000).rounded()) - start), speaker: speaker, text: word.text)
        }
        return Stored(v: 1, s: speakers, w: entries)
    }

    init(stored: Stored) throws {
        guard stored.v == 1 else { throw CocoaError(.coderReadCorrupt) }
        words = try stored.w.map { entry in
            guard entry.start >= 0, entry.length >= 0, entry.speaker >= -1, entry.speaker < stored.s.count else { throw CocoaError(.coderReadCorrupt) }
            return TranscriptWord(text: entry.text, start: Double(entry.start) / 1_000, end: Double(entry.start + entry.length) / 1_000,
                                  speaker: entry.speaker >= 0 ? stored.s[entry.speaker] : nil)
        }
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(stored) }

    public static func decode(_ data: Data) throws -> TranscriptWordList { try TranscriptWordList(stored: JSONDecoder().decode(Stored.self, from: data)) }

    /// The word list inside a transcript payload, if it has one.
    public static func fromPayload(_ data: Data) throws -> TranscriptWordList? {
        struct Payload: Decodable { let words: Stored? }
        return try JSONDecoder().decode(Payload.self, from: data).words.map { try TranscriptWordList(stored: $0) }
    }
}
