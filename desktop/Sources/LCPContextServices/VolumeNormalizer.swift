import Accelerate
import AVFoundation
import Foundation

/// A volume-normalized temporary copy of a quiet lecture recording for transcription.
///
/// Equivalent in method to ffmpeg's `highpass=f=80,dynaudnorm` with its default settings:
/// a second-order Butterworth high-pass at 80 Hz removes rumble (HVAC, desk thumps) that
/// would otherwise limit the gain; then each 500 ms frame gets the gain that brings its peak
/// to 0.95, at most 10× (+20 dB). Frame gains go through a minimum filter and a Gaussian
/// smoothing window of 31 frames (about 15 s), so the volume changes slowly and never pumps
/// between words, and the gain is interpolated sample by sample.
/// The original is only read; the copy lives in its own temporary folder, which the caller deletes.
public enum VolumeNormalizer {
    /// Recordings whose sound averages at or above this level (dBFS) are sent unchanged.
    public static let healthyDBFS: Float = -32
    static let highPassHz = 80.0
    static let frameSeconds = 0.5
    static let gaussianFrames = 31
    static let peakTarget: Float = 0.95
    static let maximumGain: Float = 10

    /// Normalizes 0…`end` (or the whole file) into a temporary mono AAC file at the source's sample rate.
    public static func makeNormalizedCopy(of url: URL, until end: TimeInterval?) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-Normalized-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let output = folder.appendingPathComponent("normalized.m4a")
        do {
            let gains = try frameGains(of: url, until: end)
            try write(url, until: end, gains: gains, to: output)
            return output
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    // MARK: High-pass

    /// RBJ biquad coefficients for a Butterworth (Q = 1/√2) high-pass, in vDSP's order [b0, b1, b2, a1, a2].
    static func highPassCoefficients(sampleRate: Double) -> [Double] {
        let w = 2 * Double.pi * min(highPassHz, sampleRate * 0.45) / sampleRate
        let alpha = sin(w) / (2 * 2.0.squareRoot() / 2)
        let cosw = cos(w)
        let a0 = 1 + alpha
        return [(1 + cosw) / 2 / a0, -(1 + cosw) / a0, (1 + cosw) / 2 / a0, -2 * cosw / a0, (1 - alpha) / a0]
    }

    /// A stateful high-pass that runs across buffers.
    final class HighPass {
        private let setup: vDSP_biquad_Setup
        private var delay = [Float](repeating: 0, count: 4)

        init(sampleRate: Double) {
            setup = vDSP_biquad_CreateSetup(VolumeNormalizer.highPassCoefficients(sampleRate: sampleRate), 1)!
        }

        deinit { vDSP_biquad_DestroySetup(setup) }

        func process(_ samples: UnsafeMutablePointer<Float>, count: Int) {
            guard count > 0 else { return }
            let input = [Float](UnsafeBufferPointer(start: samples, count: count))
            input.withUnsafeBufferPointer { source in
                vDSP_biquad(setup, &delay, source.baseAddress!, 1, samples, 1, vDSP_Length(count))
            }
        }
    }

    static func highPassed(_ samples: [Float], sampleRate: Double) -> [Float] {
        var output = samples
        let filter = HighPass(sampleRate: sampleRate)
        output.withUnsafeMutableBufferPointer { filter.process($0.baseAddress!, count: $0.count) }
        return output
    }

    // MARK: Gains

    private static func frames(in file: AVAudioFile, until end: TimeInterval?) -> AVAudioFramePosition {
        guard let end else { return file.length }
        return min(file.length, AVAudioFramePosition((end * file.processingFormat.sampleRate).rounded()))
    }

    /// Reads the (high-passed) audio once and returns one smoothed gain per frame.
    static func frameGains(of url: URL, until end: TimeInterval?) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let frameLength = max(1, Int((rate * frameSeconds).rounded()))
        let total = frames(in: file, until: end)
        let filter = HighPass(sampleRate: rate)
        var peaks: [Float] = []
        var currentPeak: Float = 0
        var inFrame = 0
        try read(file, total: total) { samples, count in
            filter.process(samples, count: count)
            var index = 0
            while index < count {
                let take = min(frameLength - inFrame, count - index)
                var peak: Float = 0
                vDSP_maxmgv(samples + index, 1, &peak, vDSP_Length(take))
                currentPeak = max(currentPeak, peak)
                inFrame += take
                index += take
                if inFrame == frameLength { peaks.append(currentPeak); currentPeak = 0; inFrame = 0 }
            }
        }
        if inFrame > 0 { peaks.append(currentPeak) }
        let raw = peaks.map { min(maximumGain, peakTarget / max($0, 1e-9)) }
        return smooth(raw)
    }

    /// dynaudnorm's smoothing: a minimum filter, then a Gaussian window, both `gaussianFrames` wide.
    static func smooth(_ gains: [Float]) -> [Float] {
        guard !gains.isEmpty else { return [] }
        let radius = gaussianFrames / 2
        let minimum = gains.indices.map { index in
            gains[max(0, index - radius)...min(gains.count - 1, index + radius)].min()!
        }
        let sigma = (Double(gaussianFrames) / 2 - 1) / 3 + 1.0 / 3
        let weights = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        return minimum.indices.map { index in
            var sum = 0.0, weight = 0.0
            for (offset, w) in zip(-radius...radius, weights) {
                let position = index + offset
                guard minimum.indices.contains(position) else { continue }
                sum += Double(minimum[position]) * w
                weight += w
            }
            return Float(sum / weight)
        }
    }

    // MARK: Output

    private static func write(_ url: URL, until end: TimeInterval?, gains: [Float], to output: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let frameLength = Double(max(1, Int((rate * frameSeconds).rounded())))
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        // LCP's own formats; below 16 kHz (imported audio) the encoder picks a rate it supports.
        if rate >= 44_100 { settings[AVEncoderBitRateKey] = 96_000 } else if rate >= 16_000 { settings[AVEncoderBitRateKey] = 32_000 }
        let writer = try AVAudioFile(forWriting: output, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let filter = HighPass(sampleRate: rate)
        let total = frames(in: file, until: end)
        guard let out = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 65_536) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var position = 0
        try read(file, total: total) { samples, count in
            filter.process(samples, count: count)
            var offset = 0
            while offset < count {
                let take = min(Int(out.frameCapacity), count - offset)
                let target = out.floatChannelData![0]
                for index in 0..<take {
                    // Gains apply at frame centres and are interpolated linearly between them.
                    let place = (Double(position + offset + index) - frameLength / 2) / frameLength
                    let lower = max(0, min(gains.count - 1, Int(place.rounded(.down))))
                    let upper = min(gains.count - 1, lower + 1)
                    let fraction = Float(max(0, min(1, place - Double(lower))))
                    let gain = gains[lower] + (gains[upper] - gains[lower]) * fraction
                    target[index] = max(-1, min(1, samples[offset + index] * gain))
                }
                out.frameLength = AVAudioFrameCount(take)
                try writer.write(from: out)
                offset += take
            }
            position += count
        }
    }

    /// Streams channel 0 of the first `total` frames.
    private static func read(_ file: AVAudioFile, total: AVAudioFramePosition,
                             _ body: (UnsafeMutablePointer<Float>, Int) throws -> Void) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        file.framePosition = 0
        var remaining = total
        while remaining > 0, file.framePosition < file.length {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(AVAudioFramePosition(buffer.frameCapacity), remaining)))
            let count = Int(buffer.frameLength)
            guard count > 0, let channel = buffer.floatChannelData?[0] else { break }
            try body(channel, count)
            remaining -= AVAudioFramePosition(count)
        }
    }
}
