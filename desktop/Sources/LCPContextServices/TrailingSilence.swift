import Accelerate
import AVFoundation
import Foundation

/// Where a lecture recording's sound ends. Recorders left on after class produce hours of
/// near-silence; only the part with sound (plus a margin) needs to go to a transcription service.
public struct TrailingSilenceAnalysis: Equatable, Sendable {
    /// Trim only when more than this much near-silence follows the end of sound.
    public static let minimumTrailingSilence: TimeInterval = 600
    /// Keep this much after the end of sound.
    public static let margin: TimeInterval = 120

    public let duration: TimeInterval
    /// The end of the last sustained sound, or nil when no clear end was found.
    public let soundEnd: TimeInterval?
    /// This recording's background level and the threshold derived from it (dBFS).
    public let backgroundDBFS: Float
    public let thresholdDBFS: Float
    /// The mean level (power average, dBFS) of the seconds with sound in the part that would be
    /// sent; trailing silence and quiet gaps don't pull it down.
    public var soundLevelDBFS: Float = -120

    public init(duration: TimeInterval, soundEnd: TimeInterval?, backgroundDBFS: Float, thresholdDBFS: Float,
                soundLevelDBFS: Float = -120) {
        self.duration = duration; self.soundEnd = soundEnd; self.backgroundDBFS = backgroundDBFS
        self.thresholdDBFS = thresholdDBFS; self.soundLevelDBFS = soundLevelDBFS
    }

    public var foundEnd: Bool { soundEnd != nil }

    /// Quiet enough that a volume-normalized copy should be sent instead.
    public var needsNormalization: Bool { soundLevelDBFS < VolumeNormalizer.healthyDBFS }

    /// Upload 0 to this time instead of the whole file; nil sends the original.
    public var trimEnd: TimeInterval? {
        guard let soundEnd, duration - soundEnd > Self.minimumTrailingSilence else { return nil }
        return min(duration, soundEnd + Self.margin)
    }

    public var sendDuration: TimeInterval { trimEnd ?? duration }
}

public enum TrailingSilenceDetector {
    /// Level windows (seconds).
    static let window: TimeInterval = 1
    /// Below this spread between the recording's loud and background levels there is no clear end.
    static let minimumContrastDB: Float = 15
    /// The threshold sits halfway between background and loud, and at least this far above background.
    static let minimumMarginDB: Float = 10
    /// "Sustained": at least 3 of 5 consecutive windows above the threshold.
    static let sustainNeeded = 3, sustainSpan = 5

    /// Reads the audio once, computing one RMS level per second. Never modifies the file.
    public static func analyze(url: URL) throws -> TrailingSilenceAnalysis {
        let (levels, duration) = try levels(url: url)
        return analyze(levels: levels, duration: duration)
    }

    /// One RMS level (dBFS) per second of channel 0, and the file's duration. Never modifies the file.
    static func levels(url: URL) throws -> (levels: [Float], duration: TimeInterval) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let framesPerWindow = AVAudioFrameCount(max(1, (format.sampleRate * window).rounded()))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerWindow * 16) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var levels: [Float] = []
        while file.framePosition < file.length {
            try file.read(into: buffer)
            let count = Int(buffer.frameLength)
            guard count > 0, let channel = buffer.floatChannelData?[0] else { break }
            var start = 0
            while start < count {
                let length = min(Int(framesPerWindow), count - start)
                // A short final window counts only if it is at least half a window.
                guard length * 2 >= Int(framesPerWindow) else { break }
                var squares: Float = 0
                vDSP_svesq(channel + start, 1, &squares, vDSP_Length(length))
                let mean = Double(squares) / Double(length)
                levels.append(mean > 0 ? Float(10 * log10(mean)) : -120)
                start += length
            }
        }
        let duration = Double(file.length) / file.fileFormat.sampleRate
        return (levels, duration)
    }

    /// The decision on per-second levels, calibrated to this recording rather than a fixed dBFS.
    static func analyze(levels: [Float], duration: TimeInterval) -> TrailingSilenceAnalysis {
        guard levels.count >= sustainSpan * 2 else {
            return TrailingSilenceAnalysis(duration: duration, soundEnd: nil, backgroundDBFS: levels.min() ?? -120,
                                           thresholdDBFS: levels.max() ?? -120, soundLevelDBFS: meanLevel(levels))
        }
        let sorted = levels.sorted()
        func percentile(_ p: Double) -> Float { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
        // The quietest 2%: a lecture with only a minute of quiet still shows its background.
        let background = percentile(0.02)
        // The top 1%: a class of a few minutes still sets the reference in a recording of many hours.
        let loud = percentile(0.99)
        let contrast = loud - background
        let threshold = background + max(minimumMarginDB, contrast / 2)
        guard contrast >= minimumContrastDB else {
            // No clear quiet stretch: every second counts toward the level.
            return TrailingSilenceAnalysis(duration: duration, soundEnd: nil, backgroundDBFS: background, thresholdDBFS: threshold,
                                           soundLevelDBFS: meanLevel(levels))
        }
        let active = levels.map { $0 > threshold }
        var end: Int?
        var index = levels.count - 1
        while index >= sustainSpan - 1 {
            let span = (index - sustainSpan + 1)...index
            if span.filter({ active[$0] }).count >= sustainNeeded {
                end = span.last { active[$0] }
                break
            }
            index -= 1
        }
        let soundEnd = end.map { min(duration, Double($0 + 1) * window) }
        var analysis = TrailingSilenceAnalysis(duration: duration, soundEnd: soundEnd, backgroundDBFS: background, thresholdDBFS: threshold)
        let sent = levels.prefix(Int((analysis.sendDuration / window).rounded(.up)))
        let sound = sent.filter { $0 > threshold }
        analysis.soundLevelDBFS = meanLevel(sound.isEmpty ? Array(sent) : sound)
        return analysis
    }

    /// The power average of per-second levels, in dBFS.
    static func meanLevel<S: Collection>(_ levels: S) -> Float where S.Element == Float {
        guard !levels.isEmpty else { return -120 }
        let power = levels.reduce(0.0) { $0 + pow(10, Double($1) / 10) } / Double(levels.count)
        return power > 0 ? max(-120, Float(10 * log10(power))) : -120
    }

    /// A temporary AAC copy of 0…`end`, in its own folder outside the library. The caller
    /// deletes the folder. The original is only read.
    public static func makeTrimmedCopy(of url: URL, until end: TimeInterval) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-Trimmed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let output = folder.appendingPathComponent("trimmed.m4a")
        do {
            let asset = AVURLAsset(url: url)
            guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                throw CocoaError(.fileWriteUnknown)
            }
            export.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: end, preferredTimescale: 600))
            if #available(macOS 15.0, *) {
                try await export.export(to: output, as: .m4a)
            } else {
                export.outputURL = output
                export.outputFileType = .m4a
                await export.export()
                if let error = export.error { throw error }
                guard export.status == .completed else { throw CocoaError(.fileWriteUnknown) }
            }
            return output
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}
