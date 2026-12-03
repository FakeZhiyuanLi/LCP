import Foundation

/// The class colour palette, in assignment order. Neighbouring entries stay far apart, including
/// under simulated deuteranopia. The desktop maps each case to its cover and dot colours.
public enum ClassColor: String, CaseIterable, Codable, Sendable {
    case cobalt, peach, mint, plum, mustard, ink, rose, teal

    public var name: String { rawValue.capitalized }

    /// Each class's colour. A stored, known choice wins. Otherwise, within each term (classes
    /// without a term form one group) and in creation order (`classes` order), a class takes the
    /// first palette colour no other class in that term uses. Classes added later never change
    /// earlier defaults. Past the palette size, colours repeat in palette order.
    public static func assignments(for classes: [ClassEnrollment]) -> [UUID: ClassColor] {
        var result: [UUID: ClassColor] = [:]
        let groups = Dictionary(grouping: classes.enumerated(), by: { $0.element.termID })
        for members in groups.values {
            let ordered = members.sorted { $0.offset < $1.offset }.map(\.element)
            var used = Set(ordered.compactMap { $0.color.flatMap(ClassColor.init(rawValue:)) })
            var position = 0
            for course in ordered {
                if let stored = course.color.flatMap(ClassColor.init(rawValue:)) {
                    result[course.id] = stored
                    continue
                }
                let colour = allCases.first { !used.contains($0) } ?? allCases[position % allCases.count]
                used.insert(colour)
                result[course.id] = colour
                position += 1
            }
        }
        return result
    }
}
