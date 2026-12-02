import AVFoundation

/// The compressed speech format for new lecture recordings: AAC-LC, 48 kHz, mono, 96 kbps.
/// Earlier versions recorded 16 kHz, mono, 32 kbps; those files stay valid.
struct AudioConfig {
    let sampleRate: Double = 48_000
    let channelCount: Int = 1
    let bitRate: Int = 96_000

    /// Sample rates a finalized recording may have: new recordings, and older or recovered
    /// pending recordings made before the format change.
    static let acceptedSampleRates: Set<Double> = [16_000, 48_000]

    var recorderSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVEncoderBitRateKey: bitRate,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
    }
}
