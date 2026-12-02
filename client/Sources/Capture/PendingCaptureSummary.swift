import Foundation

/// What a save confirmation shows for a stopped recording: where it goes, when it started, how
/// long it is, what looks wrong, and where else it could be saved.
public struct PendingCaptureSummary: Equatable, Sendable {
    public let destination: String
    public let filename: String
    public let startedAt: Date
    public let lengthLabel: String
    public let warnings: [String]
    /// Other current catalog destinations for Save to Another Destination…
    public let otherDestinations: [CaptureDestination]

    public init(pending: PendingCapture, destinations: [CaptureDestination]) {
        destination = pending.session.destination.name
        filename = pending.filename
        startedAt = pending.session.startedAt
        lengthLabel = Self.lengthLabel(pending.duration)
        warnings = pending.warnings
        otherDestinations = destinations.filter { $0.courseCode != pending.session.destination.courseCode }
    }

    public static func lengthLabel(_ duration: TimeInterval) -> String {
        let seconds = Int(max(0, duration.isFinite ? duration : 0))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
