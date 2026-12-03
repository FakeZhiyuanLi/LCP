import SwiftUI
import LCPContextCore
import LCPContextServices

// Build 121: a plan's steps as cards, with a summary row and a deadline timeline. Everything shown
// comes from LCP's own data (titles, dates, status, links) plus the model's validated wording.
// The saved plan is still the markdown; these views only present the same steps.

// MARK: Dates

/// Relative wording for a step's deadline, in the deadline's own time zone.
enum PlanDue {
    enum State: Equatable { case pastDue, soon, later }

    struct Badge: Equatable {
        let state: State
        let text: String
    }

    static func calendar(for source: PlannerSource, locale: Locale) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        calendar.timeZone = source.dueTimeZoneID.flatMap(TimeZone.init(identifier:)) ?? .current
        return calendar
    }

    /// Whole days from today to the deadline's day.
    static func dayOffset(_ date: Date, now: Date, calendar: Calendar) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    }

    static func format(_ date: Date, _ template: String, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = calendar.locale
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }

    /// "5 PM" on the hour, "9:30 AM" otherwise.
    static func time(_ date: Date, calendar: Calendar) -> String {
        format(date, calendar.component(.minute, from: date) == 0 ? "j" : "jmm", calendar: calendar)
    }

    static func shortDay(_ date: Date, now: Date, calendar: Calendar) -> String {
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return format(date, sameYear ? "MMM d" : "MMM d yyyy", calendar: calendar)
    }

    /// Past due: "Past due · Oct 26". Today and tomorrow: "Today 5 PM", "Tomorrow". This week:
    /// "Sun 11:50 PM · in 4 days". Later: "Fri Dec 11 · in 9 days". No badge without a date.
    static func badge(for source: PlannerSource, now: Date, locale: Locale = .current) -> Badge? {
        guard let date = source.dueDate else { return nil }
        let calendar = calendar(for: source, locale: locale)
        if source.isPastDue { return Badge(state: .pastDue, text: "Past due · " + shortDay(date, now: now, calendar: calendar)) }
        let days = dayOffset(date, now: now, calendar: calendar)
        let clock = source.dueDateOnly ? "" : " " + time(date, calendar: calendar)
        switch days {
        case ...0: return Badge(state: .soon, text: "Today" + clock)
        case 1: return Badge(state: .soon, text: "Tomorrow" + clock)
        case 2...6: return Badge(state: .soon, text: format(date, "EEE", calendar: calendar) + clock + " · in \(days) days")
        default:
            let day = format(date, "EEE", calendar: calendar) + " " + shortDay(date, now: now, calendar: calendar)
            return Badge(state: .later, text: day + " · in \(days) days")
        }
    }

    /// "Today", "Tomorrow", "Sun · in 4 days" or "Dec 11 · in 9 days".
    static func relativeDay(for source: PlannerSource, now: Date, locale: Locale = .current) -> String? {
        guard let date = source.dueDate else { return nil }
        let calendar = calendar(for: source, locale: locale)
        let days = dayOffset(date, now: now, calendar: calendar)
        switch days {
        case ...0: return "Today"
        case 1: return "Tomorrow"
        case 2...6: return format(date, "EEE", calendar: calendar) + " · in \(days) days"
        default: return shortDay(date, now: now, calendar: calendar) + " · in \(days) days"
        }
    }

    /// For VoiceOver: "today", "tomorrow", "Sunday", "Friday December 11", "past due October 26".
    static func spokenDay(for source: PlannerSource, now: Date, locale: Locale = .current) -> String? {
        guard let date = source.dueDate else { return nil }
        let calendar = calendar(for: source, locale: locale)
        if source.isPastDue { return "past due " + format(date, "MMMM d", calendar: calendar) }
        switch dayOffset(date, now: now, calendar: calendar) {
        case ...0: return "today"
        case 1: return "tomorrow"
        case 2...6: return format(date, "EEEE", calendar: calendar)
        default: return format(date, "EEEE", calendar: calendar) + " " + format(date, "MMMM d", calendar: calendar)
        }
    }
}

// MARK: Summary

/// The three tiles above the steps. A nil value hides its tile.
struct PlanSummary: Equatable {
    let stepCount: String
    let workTime: String?
    let unestimated: String?
    let nextDeadline: String?

    init(steps: [PlanStep], now: Date, locale: Locale = .current) {
        stepCount = "\(steps.count)"
        let estimates = steps.compactMap(\.minutes)
        if estimates.isEmpty {
            workTime = nil
            unestimated = nil
        } else {
            let total = estimates.reduce(0, +)
            workTime = total < 60 ? "about \(total) min"
                : "about \(total / 60) hr" + (total % 60 == 0 ? "" : " \(total % 60) min")
            let missing = steps.count - estimates.count
            unestimated = missing == 0 ? nil : "+ \(missing) without an estimate"
        }
        let upcoming = steps.map(\.source).filter { $0.dueDate != nil && !$0.isPastDue }
            .min { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
        if let upcoming {
            nextDeadline = PlanDue.relativeDay(for: upcoming, now: now, locale: locale)
        } else {
            nextDeadline = steps.contains { $0.source.isPastDue && $0.source.dueDate != nil } ? "Past due" : nil
        }
    }
}

// MARK: Timeline

/// Where each step sits on the deadline line, for a given width. Past-due steps sit at the left
/// edge, dated steps between Today and the latest deadline, undated steps under "No date" at the
/// right. Dots that would overlap move to the next lane up.
struct PlanTimeline: Equatable {
    enum Kind: Equatable { case pastDue, dated, undated }

    struct Dot: Equatable {
        let number: Int
        let kind: Kind
        let x: CGFloat
        let lane: Int
    }

    struct Label: Equatable {
        let text: String
        let x: CGFloat
    }

    static let dotSize: CGFloat = 22
    static let dotSpacing: CGFloat = 26
    static let labelSpacing: CGFloat = 56
    private static let edge: CGFloat = 14
    private static let zoneGap: CGFloat = 64

    let dots: [Dot]
    let labels: [Label]
    let pastDueX: CGFloat
    let todayX: CGFloat
    let lineEnd: CGFloat
    let noDateX: CGFloat
    let lanes: Int

    var height: CGFloat { CGFloat(lanes - 1) * Self.dotSpacing + Self.dotSize + 24 }
    /// The center of the bottom lane, where the line runs.
    var baseline: CGFloat { CGFloat(lanes - 1) * Self.dotSpacing + Self.dotSize / 2 }

    /// Nil when no step has a due date.
    init?(steps: [PlanStep], now: Date, width: CGFloat, locale: Locale = .current) {
        let dated = steps.filter { $0.source.dueDate != nil && !$0.source.isPastDue }
        let past = steps.filter { $0.source.dueDate != nil && $0.source.isPastDue }
        let undated = steps.filter { $0.source.dueDate == nil }
        guard !dated.isEmpty || !past.isEmpty else { return nil }
        let width = max(width, 200)
        pastDueX = Self.edge
        todayX = past.isEmpty ? Self.edge : Self.edge + Self.zoneGap
        noDateX = width - Self.edge - 16
        lineEnd = undated.isEmpty ? width - Self.edge : noDateX - Self.zoneGap

        var placed: [(number: Int, kind: Kind, x: CGFloat)] = []
        for step in past { placed.append((step.number, .pastDue, pastDueX)) }
        var dayLabels: [Label] = []
        if let first = dated.first {
            let calendar = PlanDue.calendar(for: first.source, locale: locale)
            let start = calendar.startOfDay(for: now)
            let latest = dated.compactMap(\.source.dueDate).max() ?? start
            let span = max(latest.timeIntervalSince(start), 86_400)
            let (todayX, lineEnd) = (todayX, lineEnd)
            func x(_ date: Date) -> CGFloat {
                todayX + CGFloat(min(max(date.timeIntervalSince(start) / span, 0), 1)) * (lineEnd - todayX)
            }
            for step in dated {
                guard let date = step.source.dueDate else { continue }
                placed.append((step.number, .dated, x(date)))
            }
            var seenDays = Set<Int>()
            for step in dated.sorted(by: { ($0.source.dueDate ?? .distantFuture) < ($1.source.dueDate ?? .distantFuture) }) {
                guard let date = step.source.dueDate else { continue }
                let stepCalendar = PlanDue.calendar(for: step.source, locale: locale)
                let days = PlanDue.dayOffset(date, now: now, calendar: stepCalendar)
                guard days > 0, seenDays.insert(days).inserted else { continue }
                let text = days <= 6 ? PlanDue.format(date, "EEE", calendar: stepCalendar)
                    : PlanDue.shortDay(date, now: now, calendar: stepCalendar)
                dayLabels.append(Label(text: text, x: x(date)))
            }
        }
        for step in undated { placed.append((step.number, .undated, noDateX)) }

        // Stack dots that are too close: each lane keeps the last x it used.
        var laneEnds: [CGFloat] = []
        var dots: [Dot] = []
        for item in placed.sorted(by: { ($0.x, $0.number) < ($1.x, $1.number) }) {
            let lane = laneEnds.firstIndex { item.x - $0 >= Self.dotSpacing } ?? laneEnds.count
            if lane == laneEnds.count { laneEnds.append(item.x) } else { laneEnds[lane] = item.x }
            dots.append(Dot(number: item.number, kind: item.kind, x: item.x, lane: lane))
        }
        self.dots = dots.sorted { $0.number < $1.number }
        lanes = max(1, laneEnds.count)

        // Labels left to right, never closer than labelSpacing. The latest day wins over an earlier
        // day it would collide with; Past due, Today and No date always stay.
        var labels: [(label: Label, removable: Bool)] = []
        if !past.isEmpty { labels.append((Label(text: "Past due", x: pastDueX), false)) }
        labels.append((Label(text: "Today", x: todayX), false))
        for (index, label) in dayLabels.enumerated() {
            let isLast = index == dayLabels.count - 1
            if let previous = labels.last, label.x - previous.label.x < Self.labelSpacing {
                guard isLast, previous.removable else { continue }
                labels.removeLast()
                if let before = labels.last, label.x - before.label.x < Self.labelSpacing { continue }
            }
            labels.append((label, true))
        }
        if !undated.isEmpty {
            let label = Label(text: "No date", x: noDateX)
            if let previous = labels.last, label.x - previous.label.x < Self.labelSpacing, previous.removable { labels.removeLast() }
            labels.append((label, false))
        }
        self.labels = labels.map(\.label)
    }

    /// "Deadlines: step 1 Sunday, step 2 Monday, step 3 Friday December 11. Step 4 has no date."
    static func spokenSummary(steps: [PlanStep], now: Date, locale: Locale = .current) -> String {
        let dated = steps.compactMap { step in PlanDue.spokenDay(for: step.source, now: now, locale: locale).map { "step \(step.number) \($0)" } }
        let undated = steps.filter { $0.source.dueDate == nil }.map(\.number)
        var parts: [String] = []
        if !dated.isEmpty { parts.append("Deadlines: " + dated.joined(separator: ", ") + ".") }
        switch undated.count {
        case 0: break
        case 1: parts.append("Step \(undated[0]) has no date.")
        default:
            let numbers = undated.dropLast().map(String.init).joined(separator: ", ") + " and \(undated[undated.count - 1])"
            parts.append("Steps \(numbers) have no date.")
        }
        return parts.joined(separator: " ")
    }
}

// MARK: Views

/// The plan card's body when the plan has steps: summary tiles, the deadline timeline, the steps.
struct PlanStepsView: View {
    let steps: [PlanStep]
    var now = Date()
    var classColors: [UUID: ClassColor] = [:]
    let open: (SourceCitation) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PlanSummaryRow(summary: PlanSummary(steps: steps, now: now))
            if steps.contains(where: { $0.source.dueDate != nil }) {
                PlanTimelineView(steps: steps, now: now)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(steps) { step in
                    PlanStepCard(step: step, isLast: step.id == steps.last?.id, now: now,
                                 classColor: step.source.classID.flatMap { classColors[$0] }, open: open)
                }
            }
        }
    }
}

struct PlanSummaryRow: View {
    let summary: PlanSummary

    var body: some View {
        FlowLayout(spacing: 10, lineSpacing: 10) {
            tile("Steps", summary.stepCount, nil)
            if let workTime = summary.workTime { tile("Work time", workTime, summary.unestimated) }
            if let next = summary.nextDeadline { tile("Next deadline", next, nil) }
        }
    }

    private func tile(_ label: String, _ value: String, _ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(WorkspacePalette.muted)
            Text(value).font(.title3.weight(.semibold)).foregroundStyle(WorkspacePalette.ink)
            if let detail { Text(detail).font(.caption).foregroundStyle(WorkspacePalette.muted) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(minWidth: 120, minHeight: 64, alignment: .topLeading)
        .background(WorkspacePalette.canvas, in: RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

struct PlanTimelineView: View {
    let steps: [PlanStep]
    let now: Date
    @State private var width: CGFloat = 560

    var body: some View {
        let layout = PlanTimeline(steps: steps, now: now, width: width)
        ZStack(alignment: .topLeading) {
            if let layout { drawing(layout) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: layout?.height ?? 0)
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { width = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, value in width = value }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PlanTimeline.spokenSummary(steps: steps, now: now))
    }

    private func drawing(_ layout: PlanTimeline) -> some View {
        let y = layout.baseline
        return ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: layout.todayX, y: y))
                path.addLine(to: CGPoint(x: layout.lineEnd, y: y))
            }
            .stroke(WorkspacePalette.inputBorder, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            Path { path in
                path.move(to: CGPoint(x: layout.todayX, y: y - 7))
                path.addLine(to: CGPoint(x: layout.todayX, y: y + 7))
            }
            .stroke(WorkspacePalette.ink, lineWidth: 2)
            ForEach(layout.dots, id: \.number) { dot in
                marker(dot)
                    .position(x: dot.x, y: y - CGFloat(dot.lane) * PlanTimeline.dotSpacing)
            }
            ForEach(Array(layout.labels.enumerated()), id: \.offset) { _, label in
                Text(label.text)
                    .font(.caption)
                    .foregroundStyle(label.text == "Past due" ? WorkspacePalette.warningText : WorkspacePalette.muted)
                    .fixedSize()
                    .position(x: min(max(label.x, 22), width - 22), y: y + PlanTimeline.dotSize / 2 + 10)
            }
        }
    }

    @ViewBuilder private func marker(_ dot: PlanTimeline.Dot) -> some View {
        let size = PlanTimeline.dotSize
        switch dot.kind {
        case .dated:
            Text("\(dot.number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(WorkspacePalette.onAccent)
                .frame(width: size, height: size)
                .background(WorkspacePalette.accent, in: Circle())
        case .pastDue:
            Text("\(dot.number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(WorkspacePalette.onWarning)
                .frame(width: size, height: size)
                .background(WorkspacePalette.warningText, in: Circle())
                .overlay(alignment: .topTrailing) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(WorkspacePalette.warningText)
                        .padding(1.5)
                        .background(WorkspacePalette.surface, in: Circle())
                        .offset(x: 6, y: -6)
                }
        case .undated:
            Text("\(dot.number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(WorkspacePalette.muted)
                .frame(width: size, height: size)
                .background(WorkspacePalette.surface, in: Circle())
                .overlay { Circle().strokeBorder(WorkspacePalette.muted, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2.5])) }
        }
    }
}

struct PlanStepCard: View {
    let step: PlanStep
    let isLast: Bool
    let now: Date
    var classColor: ClassColor? = nil
    let open: (SourceCitation) -> Void

    static func accessibilityHeader(_ step: PlanStep) -> String {
        "Step \(step.number), \(step.source.classLabel), \(step.source.title)"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                Text("\(step.number)")
                    .font(.callout.weight(.bold))
                    .foregroundStyle(WorkspacePalette.onAccent)
                    .frame(width: 28, height: 28)
                    .background(WorkspacePalette.accent, in: Circle())
                    .accessibilityLabel(Self.accessibilityHeader(step))
                    .accessibilityAddTraits(.isHeader)
                if !isLast {
                    Rectangle()
                        .fill(WorkspacePalette.line)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .padding(.vertical, 4)
                        .accessibilityHidden(true)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    ClassBadge(shortLabel: step.source.classLabel, color: classColor)
                        .accessibilityHidden(true)
                    title
                }
                badges
                if let quote = step.quote {
                    Text(verbatim: quote)
                        .font(.callout)
                        .foregroundStyle(WorkspacePalette.ink)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(WorkspacePalette.accent.opacity(0.6)).frame(width: 3)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let action = step.action {
                    Text(verbatim: action)
                        .font(.body)
                        .foregroundStyle(WorkspacePalette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let why = step.why {
                    Label {
                        Text(verbatim: why).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "lightbulb").accessibilityLabel("Why")
                    }
                    .font(.callout)
                    .foregroundStyle(WorkspacePalette.muted)
                }
                doneWhen
                if let supporting = step.supportingTitle, let citation = step.supportingCitation {
                    Button { open(citation) } label: {
                        Label(supporting, systemImage: "book")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(WorkspacePalette.canvas, in: Capsule())
                            .overlay { Capsule().strokeBorder(WorkspacePalette.line) }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WorkspacePalette.accent)
                    .help("Open the supporting source")
                    .accessibilityLabel("Supporting source: \(supporting)")
                }
            }
            .textSelection(.enabled)
            .padding(.bottom, isLast ? 0 : 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var title: some View {
        if let citation = step.source.citation {
            Button { open(citation) } label: {
                Text(verbatim: step.source.title)
                    .font(.headline)
                    .foregroundStyle(WorkspacePalette.accent)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.plain)
            .help("View source")
            .accessibilityLabel("View source for \(step.source.title)")
        } else {
            Text(verbatim: step.source.title).font(.headline).foregroundStyle(WorkspacePalette.ink)
        }
    }

    private var badges: some View {
        FlowLayout(spacing: 6, lineSpacing: 6) {
            if let due = PlanDue.badge(for: step.source, now: now) {
                switch due.state {
                case .pastDue:
                    badge(due.text, "exclamationmark.triangle.fill", text: WorkspacePalette.warningText, fill: WorkspacePalette.warningTint)
                case .soon:
                    badge("Due " + due.text, "calendar", text: WorkspacePalette.ink, fill: WorkspacePalette.warningTint)
                case .later:
                    badge("Due " + due.text, "calendar", text: WorkspacePalette.muted, fill: WorkspacePalette.canvas)
                }
            }
            if let minutes = step.minutes {
                badge("\(minutes) min", "clock", text: WorkspacePalette.muted, fill: WorkspacePalette.canvas)
            }
            if let status = step.source.statusNote {
                badge(status, "info.circle", text: WorkspacePalette.muted, fill: WorkspacePalette.canvas)
            }
        }
    }

    private func badge(_ text: String, _ symbol: String, text color: Color, fill: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(fill, in: Capsule())
            .overlay { Capsule().strokeBorder(WorkspacePalette.line.opacity(0.8)) }
    }

    private var doneWhen: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(WorkspacePalette.successGlyph)
                .accessibilityHidden(true)
            (Text("Done when ").fontWeight(.semibold) + Text(verbatim: step.doneWhen))
                .foregroundStyle(WorkspacePalette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkspacePalette.successTint, in: RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous))
    }
}
