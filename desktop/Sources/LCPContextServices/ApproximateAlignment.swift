import AVFoundation
import Accelerate
import Foundation
import LCPContextCore

/// Approximate section times for a transcript that has text but no word timings, computed on
/// this Mac from the recording alone.
///
/// Version 2 (build 113):
/// 1. Speech activity is measured on the volume-normalized signal (the build 108 normalizer's
///    80 Hz high-pass and dynamic gain curve, in 0.5 s frames), so a quiet, distant lecturer is
///    found as reliably as a close one.
/// 2. If the speech found is implausible for the word count (outside 1.5–4 words a second),
///    sentences spread across the span from the first to the last detected sound instead.
/// 3. Sentences are placed by word count across the speech time, within the transcript's
///    covered span only. One- and two-word sentences join a neighbour.
/// 4. Each section's rate is kept within 1.2–4.5 words a second, and every section lasts at least
///    a second, by borrowing time from its neighbours where the span allows.
/// Every function here is total: odd input yields fewer or no sections, never a trap.
public enum ApproximateAlignment {
    public static let methodVersion = 2

    static let frameSeconds = 0.5
    /// Quiet gaps shorter than this are pauses within speech.
    static let bridgeGap: TimeInterval = 2
    /// A sentence that would start this close to the end of a speech region starts in the next one.
    static let snapToNextRegion: TimeInterval = 2
    static let maximumWords = TranscriptSections.maximumWords
    /// Plausible speaking rates over detected speech (words a second).
    static let plausibleRate: ClosedRange<Double> = 1.5...4
    /// The rate each section is kept within, and its shortest length.
    static let sectionRate: ClosedRange<Double> = 1.2...4.5
    static let minimumSection: TimeInterval = 1

    // MARK: Speech activity

    /// Version 2's speech regions within 0…limit, from the volume-normalized signal.
    public static func speechTimeline(url: URL, limit: Double) throws -> [ClosedRange<Double>] {
        let levels = try normalizedLevels(url: url, limit: limit)
        return activity(levels: levels, frame: frameSeconds, limit: limit)
    }

    /// Per-frame levels (dBFS) after the normalizer's high-pass and gain curve.
    static func normalizedLevels(url: URL, limit: Double) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        guard rate > 0, limit.isFinite, limit > 0 else { return [] }
        let frameLength = max(1, Int((rate * frameSeconds).rounded()))
        let total = min(file.length, AVAudioFramePosition(limit * rate))
        let filter = VolumeNormalizer.HighPass(sampleRate: rate)
        var power: [Float] = [], peaks: [Float] = []
        var sum: Float = 0, peak: Float = 0, inFrame = 0
        try VolumeNormalizer.read(file, total: total) { samples, count in
            filter.process(samples, count: count)
            var index = 0
            while index < count {
                let take = min(frameLength - inFrame, count - index)
                var squares: Float = 0, maximum: Float = 0
                vDSP_svesq(samples + index, 1, &squares, vDSP_Length(take))
                vDSP_maxmgv(samples + index, 1, &maximum, vDSP_Length(take))
                sum += squares; peak = max(peak, maximum); inFrame += take; index += take
                if inFrame == frameLength {
                    power.append(sum / Float(frameLength)); peaks.append(peak)
                    sum = 0; peak = 0; inFrame = 0
                }
            }
        }
        if inFrame * 2 >= frameLength { power.append(sum / Float(inFrame)); peaks.append(peak) }
        let gains = VolumeNormalizer.smooth(peaks.map { min(VolumeNormalizer.maximumGain, VolumeNormalizer.peakTarget / max($0, 1e-9)) })
        return zip(power, gains).map { value, gain in
            let level = value > 0 ? 10 * log10(value) : -120
            return max(-120, level + 20 * log10(max(gain, 1e-6)))
        }
    }

    /// Frames well above the recording's own background, joined across short pauses.
    static func activity(levels: [Float], frame: Double, limit: Double) -> [ClosedRange<Double>] {
        guard limit.isFinite, limit > 0, frame > 0, levels.count >= 4 else { return [] }
        let sorted = levels.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return [] }
        func percentile(_ p: Double) -> Float { sorted[min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))] }
        let background = percentile(0.02), loud = percentile(0.98)
        let contrast = loud - background
        guard contrast >= 8 else { return [0...limit] } // no clear quiet: treat it all as speech
        let threshold = background + max(6, contrast * 0.3)
        var regions: [ClosedRange<Double>] = []
        for (index, level) in levels.enumerated() where level.isFinite && level > threshold {
            let start = Double(index) * frame
            guard start < limit else { break }
            let end = min(limit, start + frame)
            if let last = regions.last, start - last.upperBound <= bridgeGap {
                regions[regions.count - 1] = last.lowerBound...max(last.upperBound, end)
            } else if end > start {
                regions.append(start...end)
            }
        }
        return regions
    }

    /// Build 112's detector (raw one-second levels), kept to compare against.
    public static func rawSpeechTimeline(url: URL) throws -> [ClosedRange<Double>] {
        let (levels, duration) = try TrailingSilenceDetector.levels(url: url)
        let analysis = TrailingSilenceDetector.analyze(levels: levels, duration: duration)
        var regions: [ClosedRange<Double>] = []
        for (index, level) in levels.enumerated() where level > analysis.thresholdDBFS {
            let start = Double(index), end = min(duration, Double(index + 1))
            guard end > start else { continue }
            if let last = regions.last, start - last.upperBound <= 3 { regions[regions.count - 1] = last.lowerBound...end }
            else { regions.append(start...end) }
        }
        return regions.isEmpty ? [0...max(duration, 0.001)] : regions
    }

    // MARK: Text

    /// The text's sentences, in order: split after . ? ! …, long ones split into word chunks.
    public static func sentences(in text: String) -> [String] {
        var sentences: [String] = []
        var current: [Substring] = []
        for word in text.split(whereSeparator: { $0.isWhitespace }) {
            current.append(word)
            if TranscriptSections.endsSentence(String(word)) || current.count >= maximumWords {
                sentences.append(current.joined(separator: " "))
                current = []
            }
        }
        if !current.isEmpty { sentences.append(current.joined(separator: " ")) }
        return sentences
    }

    /// Sentences with one- and two-word ones ("Okay.", "Right.") joined to the previous sentence
    /// (the first joins the next).
    static func mergedSentences(in text: String) -> [String] {
        var merged: [String] = []
        var pending: String?
        for sentence in sentences(in: text) {
            let short = sentence.split(separator: " ").count <= 2
            if short, let last = merged.indices.last { merged[last] += " " + sentence; continue }
            if short { pending = (pending.map { $0 + " " } ?? "") + sentence; continue }
            merged.append((pending.map { $0 + " " } ?? "") + sentence)
            pending = nil
        }
        if let pending {
            if let last = merged.indices.last { merged[last] += " " + pending } else { merged.append(pending) }
        }
        return merged
    }

    // MARK: Placement

    /// Version 2 from the recording: speech on the normalized signal, within 0…limit.
    public static func align(text: String, audio: URL, limit: Double) throws -> [TranscriptCue] {
        guard limit.isFinite, limit > 0 else { return [] }
        return align(text: text, speech: try speechTimeline(url: audio, limit: limit), duration: limit)
    }

    /// Sections placed across `speech`, clipped to 0…duration. Total: never traps.
    public static func align(text: String, speech: [ClosedRange<Double>], duration: Double) -> [TranscriptCue] {
        guard duration.isFinite, duration > 0 else { return [] }
        let sentences = mergedSentences(in: text)
        guard !sentences.isEmpty else { return [] }
        let counts = sentences.map { max(1, $0.split(separator: " ").count) }
        let totalWords = Double(counts.reduce(0, +))

        var regions = clipped(speech, to: duration)
        var speechTime = regions.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        // Implausible speech for the word count: use the span from the first to the last sound.
        if regions.isEmpty || speechTime <= 0 || !plausibleRate.contains(totalWords / speechTime) {
            let first = regions.first?.lowerBound ?? 0
            let last = regions.last?.upperBound ?? duration
            regions = last > first ? [first...last] : [0...duration]
            if let only = regions.first, !plausibleRate.contains(totalWords / (only.upperBound - only.lowerBound)) {
                regions = [0...duration]
            }
            speechTime = regions.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        }
        guard speechTime > 0 else { return [] }

        func time(at offset: Double, isStart: Bool) -> Double {
            var remaining = offset
            for (index, region) in regions.enumerated() {
                let length = region.upperBound - region.lowerBound
                if isStart, remaining < length {
                    if length - remaining < snapToNextRegion, index + 1 < regions.count { return regions[index + 1].lowerBound }
                    return region.lowerBound + remaining
                }
                if !isStart, remaining <= length { return region.lowerBound + remaining }
                remaining -= length
            }
            return regions[regions.count - 1].upperBound
        }

        var starts: [Double] = [], ends: [Double] = []
        var cumulative = 0
        for count in counts {
            starts.append(time(at: Double(cumulative) / totalWords * speechTime, isStart: true))
            cumulative += count
            ends.append(time(at: Double(cumulative) / totalWords * speechTime, isStart: false))
        }
        balance(starts: &starts, ends: &ends, words: counts, limit: duration)

        var cues: [TranscriptCue] = []
        for index in sentences.indices {
            var start = starts[index], end = ends[index]
            if let last = cues.last { start = max(start, last.end) }
            start = min(max(0, start), duration)
            end = min(max(end, start), duration)
            if end - start < 0.01 {
                // No room: join the previous section (or the next, for the first).
                if let last = cues.indices.last { cues[last].text += " " + sentences[index]; continue }
                end = min(duration, start + minimumSection)
                if end <= start { start = max(0, end - minimumSection) }
                guard end > start else { continue }
            }
            cues.append(TranscriptCue(start: start, end: end, text: sentences[index]))
        }
        return cues
    }

    static func clipped(_ speech: [ClosedRange<Double>], to duration: Double) -> [ClosedRange<Double>] {
        speech.compactMap { region -> ClosedRange<Double>? in
            guard region.lowerBound.isFinite, region.upperBound.isFinite else { return nil }
            let lower = max(0, region.lowerBound), upper = min(duration, region.upperBound)
            return upper > lower ? lower...upper : nil // a region past the covered span is dropped, never reversed
        }.sorted { $0.lowerBound < $1.lowerBound }
    }

    /// Keeps each section within the rate band and at least a second long by moving its
    /// boundaries into neighbouring time: a too-slow section gives up time, a too-fast one
    /// takes free time or a neighbour's spare time. Order and the 0…limit span are preserved.
    static func balance(starts: inout [Double], ends: inout [Double], words: [Int], limit: Double) {
        let count = starts.count
        guard count > 0 else { return }
        func shortest(_ i: Int) -> Double { max(minimumSection, Double(words[i]) / sectionRate.upperBound) }
        func longest(_ i: Int) -> Double { max(shortest(i), Double(words[i]) / sectionRate.lowerBound) }
        for _ in 0..<6 {
            for i in 0..<count {
                // Too slow: give time back, keeping the middle of the section.
                let length = ends[i] - starts[i]
                if length > longest(i) {
                    let excess = length - longest(i)
                    starts[i] += excess / 2; ends[i] -= excess / 2
                }
            }
            for i in 0..<count {
                var need = shortest(i) - (ends[i] - starts[i])
                guard need > 0 else { continue }
                // Forward: free time before the next section, then the next section's spare time.
                let nextStart = i + 1 < count ? starts[i + 1] : limit
                let nextSpare = i + 1 < count ? max(0, (ends[i + 1] - starts[i + 1]) - shortest(i + 1)) : 0
                let forward = min(need, max(0, nextStart - ends[i]) + nextSpare)
                ends[i] += forward
                if i + 1 < count, ends[i] > starts[i + 1] { starts[i + 1] = ends[i] }
                need -= forward
                guard need > 0 else { continue }
                let previousEnd = i > 0 ? ends[i - 1] : 0
                let previousSpare = i > 0 ? max(0, (ends[i - 1] - starts[i - 1]) - shortest(i - 1)) : 0
                let backward = min(need, max(0, starts[i] - previousEnd) + previousSpare)
                starts[i] -= backward
                if i > 0, starts[i] < ends[i - 1] { ends[i - 1] = starts[i] }
            }
        }
        for i in 0..<count {
            starts[i] = min(max(0, starts[i]), limit)
            ends[i] = min(max(ends[i], starts[i]), limit)
        }
    }

    // MARK: Build 112's method, for comparison only

    /// The version 1 placement (no rate checks, no merging), made safe against regions outside
    /// the span. Used only to measure the improvement.
    public static func alignVersion1(text: String, speech: [ClosedRange<Double>], duration: Double) -> [TranscriptCue] {
        guard duration.isFinite, duration > 0 else { return [] }
        let sentences = sentences(in: text)
        guard !sentences.isEmpty else { return [] }
        var regions = clipped(speech, to: duration)
        if regions.isEmpty { regions = [0...duration] }
        let speechTime = regions.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        let counts = sentences.map { max(1, $0.split(separator: " ").count) }
        let totalWords = Double(counts.reduce(0, +))
        func time(_ offset: Double) -> Double {
            var remaining = offset
            for region in regions {
                let length = region.upperBound - region.lowerBound
                if remaining <= length { return region.lowerBound + remaining }
                remaining -= length
            }
            return regions[regions.count - 1].upperBound
        }
        var cues: [TranscriptCue] = []
        var cumulative = 0
        for (sentence, count) in zip(sentences, counts) {
            var start = time(Double(cumulative) / totalWords * speechTime)
            cumulative += count
            var end = time(Double(cumulative) / totalWords * speechTime)
            if let last = cues.last { start = max(start, last.end) }
            if end <= start { end = min(duration, start + 0.5) }
            guard end > start else { if let last = cues.indices.last { cues[last].text += " " + sentence }; continue }
            cues.append(TranscriptCue(start: start, end: end, text: sentence))
        }
        return cues
    }
}
