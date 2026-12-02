import Foundation

/// Notices a lecture recording that stays very quiet, from the level-meter samples the
/// recorder already takes (the meter's short-term average power, in dBFS, about every 0.1 s).
///
/// Readings are averaged as power, so pauses between words pull the level down the way they
/// do in a file-level loudness measurement: this tracks a recording's mean volume. A distant
/// lecturer recorded at about −42 dBFS mean transcribed about twice as badly as a −30 dBFS
/// lecture, so the hint starts below −40 dBFS and clears above −37 dBFS (hysteresis, so it
/// doesn't flicker), judged over the last two minutes. It never stops or changes a recording.
public struct QuietRecordingDetector: Equatable, Sendable {
    /// Below this mean level (dBFS) a recording counts as very quiet.
    public static let quietDBFS: Float = -40
    /// Once shown, the hint clears only above this level.
    public static let clearDBFS: Float = -37
    /// The stretch judged, and the least audio needed for any verdict.
    public static let window: TimeInterval = 120
    /// Readings below this are treated as this (digital silence reads as −120 or −∞).
    static let floorDBFS: Float = -120

    private struct Bucket: Equatable, Sendable { var second: Int; var power: Double; var count: Int }

    private var buckets: [Bucket] = []
    private var firstTime: TimeInterval?
    private var lastTime: TimeInterval?
    private var totalPower: Double = 0
    private var totalCount = 0
    public private(set) var isQuiet = false

    public init() {}

    public mutating func add(averageDBFS: Float, at time: TimeInterval) {
        guard time.isFinite else { return }
        let level = averageDBFS.isFinite ? max(Self.floorDBFS, min(0, averageDBFS)) : Self.floorDBFS
        let power = pow(10, Double(level) / 10)
        if firstTime == nil { firstTime = time }
        lastTime = max(lastTime ?? time, time)
        totalPower += power
        totalCount += 1
        let second = Int(time.rounded(.down))
        if let last = buckets.indices.last, buckets[last].second == second {
            buckets[last].power += power
            buckets[last].count += 1
        } else {
            buckets.append(Bucket(second: second, power: power, count: 1))
        }
        let oldest = second - Int(Self.window) + 1
        if let drop = buckets.firstIndex(where: { $0.second >= oldest }), drop > 0 { buckets.removeFirst(drop) }

        guard let firstTime, time - firstTime >= Self.window - 1 else { return }
        let count = buckets.reduce(0) { $0 + $1.count }
        guard count > 0 else { return }
        let recent = Self.decibels(buckets.reduce(0) { $0 + $1.power } / Double(count))
        if isQuiet { if recent > Self.clearDBFS { isQuiet = false } }
        else if recent < Self.quietDBFS { isQuiet = true }
    }

    /// The whole recording's mean level, once at least two minutes were measured.
    public var recordingAverageDBFS: Float? {
        guard let firstTime, let lastTime, lastTime - firstTime >= Self.window - 1, totalCount > 0 else { return nil }
        return Self.decibels(totalPower / Double(totalCount))
    }

    public var recordingWasQuiet: Bool { (recordingAverageDBFS ?? 0) < Self.quietDBFS }

    private static func decibels(_ power: Double) -> Float {
        power > 0 ? max(floorDBFS, Float(10 * log10(power))) : floorDBFS
    }
}
