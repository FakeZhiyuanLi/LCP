import Foundation

/// The student's class order (build 123), used by every list of classes.
///
/// Terms keep their order. Within a term, classes with a saved position come first in that order;
/// the rest follow A to Z by short label. A term nobody reordered is therefore A to Z. Classes with
/// no term (or an unknown one) follow the terms. Moves return new positions for one term only and
/// never reorder `ContextState.classes`, whose order sets the default colours.
public enum ClassOrder {
    public static func sorted(_ classes: [ClassEnrollment], terms: [AcademicTerm]) -> [ClassEnrollment] {
        let known = Set(terms.map(\.id))
        var result: [ClassEnrollment] = []
        for term in terms { result += withinTerm(classes.filter { $0.termID == term.id }) }
        var leftoverOrder: [UUID?] = []
        for course in classes where course.termID.map({ !known.contains($0) }) ?? true {
            if !leftoverOrder.contains(course.termID) { leftoverOrder.append(course.termID) }
        }
        // Classes without a term first among the leftovers, as the "No term" group.
        leftoverOrder.sort { ($0 == nil ? 0 : 1) < ($1 == nil ? 0 : 1) }
        for termID in leftoverOrder { result += withinTerm(classes.filter { $0.termID == termID }) }
        return result
    }

    /// One term's classes in order.
    public static func withinTerm(_ classes: [ClassEnrollment]) -> [ClassEnrollment] {
        classes.sorted { lhs, rhs in
            switch (lhs.sidebarPosition, rhs.sidebarPosition) {
            case let (l?, r?) where l != r: return l < r
            case (.some, nil): return true
            case (nil, .some): return false
            default:
                let order = lhs.shortLabel.localizedStandardCompare(rhs.shortLabel)
                if order != .orderedSame { return order == .orderedAscending }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    private static func term(of id: UUID, in classes: [ClassEnrollment]) -> [ClassEnrollment]? {
        guard let course = classes.first(where: { $0.id == id }) else { return nil }
        return withinTerm(classes.filter { $0.termID == course.termID })
    }

    /// Positions 0..<n for a term in the given order.
    private static func numbered(_ ordered: [ClassEnrollment]) -> [UUID: Int?] {
        Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element.id, Optional($0.offset)) })
    }

    /// Moves a class up (negative) or down among the term's visible classes. Hidden classes (such as
    /// archived ones while Show Archived is off) keep their places. Nil when it can't move that far.
    public static func positions(moving id: UUID, by delta: Int, in classes: [ClassEnrollment],
                                 visible: (ClassEnrollment) -> Bool) -> [UUID: Int?]? {
        guard delta != 0, var ordered = term(of: id, in: classes) else { return nil }
        let shown = ordered.filter(visible)
        guard let index = shown.firstIndex(where: { $0.id == id }) else { return nil }
        let target = index + delta
        guard shown.indices.contains(target) else { return nil }
        let anchor = shown[target].id
        let moving = ordered.remove(at: ordered.firstIndex { $0.id == id }!)
        let anchorIndex = ordered.firstIndex { $0.id == anchor }!
        ordered.insert(moving, at: delta < 0 ? anchorIndex : anchorIndex + 1)
        return numbered(ordered)
    }

    public static func canMove(_ id: UUID, by delta: Int, in classes: [ClassEnrollment], visible: (ClassEnrollment) -> Bool) -> Bool {
        positions(moving: id, by: delta, in: classes, visible: visible) != nil
    }

    /// The two gaps beside the dragged class (above and below it) leave the order as it is.
    public static func isNoOpGap(_ gap: Int, draggedIndex: Int) -> Bool {
        gap == draggedIndex || gap == draggedIndex + 1
    }

    /// A drag into a gap between the term's visible rows: gap k is between visible row k−1 and row k
    /// (0 above the first, n below the last). Hidden classes keep their places. Nil when the class
    /// isn't a visible row of `termID`, the gap is out of range, or the gap is beside the class.
    public static func positions(moving id: UUID, toGap gap: Int, termID: UUID?, in classes: [ClassEnrollment],
                                 visible: (ClassEnrollment) -> Bool) -> [UUID: Int?]? {
        guard let dragged = classes.first(where: { $0.id == id }), dragged.termID == termID,
              var ordered = term(of: id, in: classes) else { return nil }
        let shown = ordered.filter(visible)
        guard let index = shown.firstIndex(where: { $0.id == id }), (0...shown.count).contains(gap),
              !isNoOpGap(gap, draggedIndex: index) else { return nil }
        let moving = ordered.remove(at: ordered.firstIndex { $0.id == id }!)
        if gap == shown.count {
            let anchor = ordered.firstIndex { $0.id == shown[shown.count - 1].id }!
            ordered.insert(moving, at: anchor + 1)
        } else {
            let anchor = ordered.firstIndex { $0.id == shown[gap].id }!
            ordered.insert(moving, at: anchor)
        }
        return numbered(ordered)
    }

    /// "Sort Term A to Z": clears every position in the term.
    public static func clearedPositions(termID: UUID?, in classes: [ClassEnrollment]) -> [UUID: Int?] {
        Dictionary(uniqueKeysWithValues: classes.filter { $0.termID == termID }.map { ($0.id, Optional<Int>.none) })
    }
}
