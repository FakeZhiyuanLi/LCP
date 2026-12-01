import Foundation

/// The app's marketing version and build number, plus optional details from the
/// `BuildReceipt.json` that `build-app.sh` places in the bundle's resources.
/// Every input is optional so Swift package and Xcode debug runs still show a version.
struct AppVersionInfo: Equatable, Sendable {
    /// The receipt lists source digests, so it is tens of kilobytes; anything larger is ignored.
    static let maximumReceiptBytes = 1 << 20

    let version: String?
    let build: String?
    /// The first seven characters of the receipt's `git_head`.
    let revision: String?
    let hasUncommittedChanges: Bool?
    let builtAt: Date?

    init(infoDictionary: [String: Any]?, receipt: Data?) {
        version = Self.plistString(infoDictionary?["CFBundleShortVersionString"])
        build = Self.plistString(infoDictionary?["CFBundleVersion"])

        let fields = receipt
            .flatMap { try? JSONSerialization.jsonObject(with: $0) }
            .flatMap { $0 as? [String: Any] } ?? [:]
        if let head = fields["git_head"] as? String, head.count >= 7,
           head.allSatisfy({ $0.isHexDigit }) {
            revision = String(head.prefix(7)).lowercased()
        } else {
            revision = nil
        }
        // JSONSerialization represents JSON booleans as NSNumber; reject plain numbers.
        if let dirty = fields["git_dirty"] as? NSNumber, CFGetTypeID(dirty) == CFBooleanGetTypeID() {
            hasUncommittedChanges = dirty.boolValue
        } else {
            hasUncommittedChanges = nil
        }
        builtAt = (fields["built_at"] as? String).flatMap(Self.parseInstant)
    }

    /// The sidebar line, for example "Version 0.4.68 (91)".
    var label: String {
        let base = "Version \(version ?? "unknown")"
        return build.map { "\(base) (\($0))" } ?? base
    }

    var accessibilityLabel: String {
        let base = "LCP Desktop version \(version ?? "unknown")"
        return build.map { "\(base), build \($0)" } ?? base
    }

    /// Build details when the receipt supplies them, otherwise the version line.
    func tooltip(timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        var parts: [String] = []
        let changes = hasUncommittedChanges.map { $0 ? "with uncommitted changes" : "no uncommitted changes" }
        if let revision {
            parts.append(["Revision \(revision)", changes].compactMap { $0 }.joined(separator: ", "))
        } else if let changes {
            parts.append(changes.prefix(1).uppercased() + changes.dropFirst())
        }
        if let builtAt {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.dateFormat = "d MMM yyyy, HH:mm"
            parts.append("Built \(formatter.string(from: builtAt))")
        }
        return parts.isEmpty ? label : parts.joined(separator: " · ")
    }

    /// Reads at most `maximumReceiptBytes` from a regular file; returns nil on any failure.
    static func readReceipt(at url: URL?) -> Data? {
        guard let url, url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= maximumReceiptBytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumReceiptBytes + 1),
              data.count <= maximumReceiptBytes else { return nil }
        return data
    }

    private static func plistString(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, !text.contains("$(") else { return nil }
        return text
    }

    /// Parses Python's `isoformat()` output, which may carry microseconds.
    private static func parseInstant(_ text: String) -> Date? {
        let whole = text.replacingOccurrences(of: #"\.\d+(?=(Z|[+-]\d{2}:?\d{2})$)"#, with: "",
                                              options: .regularExpression)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: whole)
    }
}
