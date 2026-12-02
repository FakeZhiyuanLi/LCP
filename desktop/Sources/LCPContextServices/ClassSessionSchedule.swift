import Foundation

/// Reads a class session's length from `ClassEnrollment.sessionDetails`, which is free text the
/// student typed or pasted ("TuTh 3:30–4:50 PM", "MWF 10:00-10:50a", "11:00 AM - 12:20 PM").
/// Only an explicit start–end time range counts; days and a lone start time are ignored. With
/// several ranges (lecture and discussion) the longest is the class session.
public enum ClassSessionSchedule {
    /// Plausible class sessions; anything outside is treated as unparseable.
    static let shortest: TimeInterval = 10 * 60
    static let longest: TimeInterval = 5 * 3_600

    private static let range = try! NSRegularExpression(
        pattern: #"(?<![\d:])(\d{1,2})(?::([0-5]\d))?\s*([ap])?\.?\s*(?:m\.?)?\s*(?:-|–|—|to)\s*(\d{1,2})(?::([0-5]\d))?\s*([ap])?\.?(?:\s*m\.?)?(?![\d:])"#,
        options: [.caseInsensitive])

    public static func sessionLength(in details: String?) -> TimeInterval? {
        guard let details, !details.isEmpty else { return nil }
        let text = details as NSString
        var lengths: [TimeInterval] = []
        for match in range.matches(in: details, range: NSRange(location: 0, length: text.length)) {
            func group(_ index: Int) -> String? {
                let r = match.range(at: index)
                return r.location == NSNotFound ? nil : text.substring(with: r).lowercased()
            }
            guard let startHour = group(1).flatMap(Int.init), let endHour = group(4).flatMap(Int.init),
                  (1...12).contains(startHour), (1...12).contains(endHour) else { continue }
            let startMinute = group(2).flatMap(Int.init) ?? 0, endMinute = group(5).flatMap(Int.init) ?? 0
            let startMeridiem = group(3), endMeridiem = group(6)
            // "1-2" alone is too ambiguous (a page range, a score): require minutes or a meridiem.
            guard group(2) != nil || group(5) != nil || startMeridiem != nil || endMeridiem != nil else { continue }
            if let length = length(startHour, startMinute, startMeridiem, endHour, endMinute, endMeridiem),
               (shortest...longest).contains(length) {
                lengths.append(length)
            }
        }
        return lengths.max()
    }

    private static func length(_ sh: Int, _ sm: Int, _ smer: String?,
                               _ eh: Int, _ em: Int, _ emer: String?) -> TimeInterval? {
        func minutes(_ hour: Int, _ minute: Int, _ meridiem: String) -> Int {
            (hour % 12 + (meridiem == "p" ? 12 : 0)) * 60 + minute
        }
        let day = 24 * 60
        if let emer {
            let end = minutes(eh, em, emer)
            if let smer {
                let start = minutes(sh, sm, smer)
                return end > start ? TimeInterval(end - start) * 60 : nil
            }
            // "3:30–4:50 PM", "11:00-12:20p": the start takes whichever half of the day gives the
            // shortest positive session.
            let candidates = ["a", "p"].map { end - minutes(sh, sm, $0) }.filter { $0 > 0 && $0 < day }
            return candidates.min().map { TimeInterval($0) * 60 }
        }
        if let smer {
            // "11:00am-12:20": the end follows the start on the same 12-hour clock.
            let start = minutes(sh, sm, smer)
            let candidates = ["a", "p"].map { minutes(eh, em, $0) - start }.filter { $0 > 0 }
            return candidates.min().map { TimeInterval($0) * 60 }
        }
        // No meridiem at all ("9-9:50", "9:30-10:50"): a 12-hour clock difference.
        let difference = ((eh % 12) * 60 + em - (sh % 12) * 60 - sm + 12 * 60) % (12 * 60)
        return difference > 0 ? TimeInterval(difference) * 60 : nil
    }
}
