import Foundation
import XCTest
import LCPContextCore
@testable import LCPContextServices
@testable import LCPDesktop

/// Build 121: what the plan's step cards, summary tiles and deadline timeline say. Fixed clock,
/// US English, Pacific time. Fictional classes only.
final class PlanStepsPresentationTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")
    private let zone = "America/Los_Angeles"
    /// Wednesday, December 2, 2026, 10:00 AM in Los Angeles.
    private let now = ISO8601DateFormatter().date(from: "2026-12-02T18:00:00Z")!

    private func at(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private func source(_ title: String, due: Date?, dateOnly: Bool = false, pastDue: Bool = false, status: String? = nil) -> PlannerSource {
        PlannerSource(id: UUID(), classLabel: "FICT 101", title: title, kind: "assignment", timing: due == nil ? "No due date listed" : "Due",
                      progress: nil, citation: nil, excerpt: "", isPastDue: pastDue, statusNote: status,
                      dueDate: due, dueDateOnly: dateOnly, dueTimeZoneID: due == nil ? nil : zone)
    }

    private func step(_ number: Int, _ source: PlannerSource, minutes: Int? = nil) -> PlanStep {
        PlanStep(number: number, source: source, action: "Do it.", why: "Because.", doneWhen: "it is done.", minutes: minutes,
                 supportingTitle: nil, supportingCitation: nil)
    }

    // MARK: Due badges

    func testDueBadgeStates() {
        // Dates keep the system's narrow no-break space before AM and PM.
        func badge(_ source: PlannerSource) -> PlanDue.Badge? {
            PlanDue.badge(for: source, now: now, locale: locale).map { .init(state: $0.state, text: $0.text.replacingOccurrences(of: "\u{202F}", with: " ")) }
        }
        XCTAssertEqual(badge(source("Late", due: at("2026-10-26T15:00:00Z"), pastDue: true)),
                       PlanDue.Badge(state: .pastDue, text: "Past due · Oct 26"))
        XCTAssertEqual(badge(source("Today", due: at("2026-12-03T01:00:00Z"))), PlanDue.Badge(state: .soon, text: "Today 5 PM"))
        XCTAssertEqual(badge(source("Tomorrow", due: at("2026-12-03T17:30:00Z"))), PlanDue.Badge(state: .soon, text: "Tomorrow 9:30 AM"))
        XCTAssertEqual(badge(source("Tomorrow, day only", due: at("2026-12-03T08:00:00Z"), dateOnly: true)),
                       PlanDue.Badge(state: .soon, text: "Tomorrow"))
        XCTAssertEqual(badge(source("Sunday", due: at("2026-12-07T07:50:00Z"))), PlanDue.Badge(state: .soon, text: "Sun 11:50 PM · in 4 days"))
        XCTAssertEqual(badge(source("Later", due: at("2026-12-12T01:00:00Z"))), PlanDue.Badge(state: .later, text: "Fri Dec 11 · in 9 days"))
        XCTAssertNil(badge(source("No date", due: nil)))
    }

    // MARK: Summary

    func testSummaryTotalsAndWording() {
        let steps = [
            step(1, source("A", due: at("2026-12-07T07:50:00Z")), minutes: 25),
            step(2, source("B", due: at("2026-10-26T15:00:00Z"), pastDue: true), minutes: 45),
            step(3, source("C", due: nil)),
            step(4, source("D", due: at("2026-12-12T01:00:00Z"))),
        ]
        let summary = PlanSummary(steps: steps, now: now, locale: locale)
        XCTAssertEqual(summary.stepCount, "4")
        XCTAssertEqual(summary.workTime, "about 1 hr 10 min")
        XCTAssertEqual(summary.unestimated, "+ 2 without an estimate")
        XCTAssertEqual(summary.nextDeadline, "Sun · in 4 days")

        let short = PlanSummary(steps: [step(1, source("A", due: at("2026-12-03T17:30:00Z")), minutes: 40)], now: now, locale: locale)
        XCTAssertEqual(short.workTime, "about 40 min")
        XCTAssertNil(short.unestimated)
        XCTAssertEqual(short.nextDeadline, "Tomorrow")
        XCTAssertEqual(PlanSummary(steps: [step(1, source("A", due: nil), minutes: 120)], now: now, locale: locale).workTime, "about 2 hr")

        let pastOnly = PlanSummary(steps: [step(1, source("B", due: at("2026-10-26T15:00:00Z"), pastDue: true)), step(2, source("C", due: nil))],
                                   now: now, locale: locale)
        XCTAssertNil(pastOnly.workTime, "No tile when no step has an estimate")
        XCTAssertNil(pastOnly.unestimated)
        XCTAssertEqual(pastOnly.nextDeadline, "Past due")
        XCTAssertNil(PlanSummary(steps: [step(1, source("C", due: nil))], now: now, locale: locale).nextDeadline)
        XCTAssertEqual(PlanSummary(steps: [step(1, source("Later", due: at("2026-12-12T01:00:00Z")))], now: now, locale: locale).nextDeadline,
                       "Dec 11 · in 9 days")
    }

    // MARK: Timeline

    func testTimelinePlacesPastDueDatedAndUndatedSteps() throws {
        let steps = [
            step(1, source("Sunday", due: at("2026-12-07T07:50:00Z"))),
            step(2, source("Late", due: at("2026-10-26T15:00:00Z"), pastDue: true)),
            step(3, source("Later", due: at("2026-12-12T01:00:00Z"))),
            step(4, source("No date", due: nil)),
        ]
        let timeline = try XCTUnwrap(PlanTimeline(steps: steps, now: now, width: 600, locale: locale))
        let byNumber = Dictionary(uniqueKeysWithValues: timeline.dots.map { ($0.number, $0) })
        XCTAssertEqual(byNumber[2]?.kind, .pastDue)
        XCTAssertEqual(byNumber[2]?.x, timeline.pastDueX, "Past due sits at the left edge")
        XCTAssertLessThan(timeline.pastDueX, timeline.todayX)
        XCTAssertEqual(byNumber[4]?.kind, .undated)
        XCTAssertEqual(byNumber[4]?.x, timeline.noDateX)
        XCTAssertGreaterThan(timeline.noDateX, timeline.lineEnd)
        XCTAssertEqual(byNumber[3]?.x, timeline.lineEnd, "The latest deadline ends the line")
        let first = try XCTUnwrap(byNumber[1]?.x)
        XCTAssertGreaterThan(first, timeline.todayX)
        XCTAssertLessThan(first, timeline.lineEnd)
        XCTAssertEqual(timeline.labels.map(\.text), ["Past due", "Today", "Sun", "Dec 11", "No date"])
        XCTAssertTrue(timeline.dots.allSatisfy { $0.lane == 0 })
        XCTAssertLessThanOrEqual(timeline.noDateX, 600)
        XCTAssertNil(PlanTimeline(steps: [step(1, source("No date", due: nil))], now: now, width: 600, locale: locale),
                     "No timeline without a due date")
    }

    func testCloseDatesStackWithoutOverlapping() throws {
        let steps = [
            step(1, source("A", due: at("2026-12-07T07:50:00Z"))),
            step(2, source("B", due: at("2026-12-07T08:00:00Z"))),
            step(3, source("C", due: at("2026-12-07T09:00:00Z"))),
            step(4, source("D", due: at("2026-12-12T01:00:00Z"))),
        ]
        for width in [450.0, 700, 1_000] {
            let timeline = try XCTUnwrap(PlanTimeline(steps: steps, now: now, width: width, locale: locale))
            XCTAssertEqual(timeline.dots.map(\.lane).sorted(), [0, 0, 1, 2])
            XCTAssertEqual(timeline.lanes, 3)
            for a in timeline.dots { for b in timeline.dots where a.number < b.number && a.lane == b.lane {
                XCTAssertGreaterThanOrEqual(abs(a.x - b.x), PlanTimeline.dotSpacing, "Dots in one lane never overlap")
            } }
            XCTAssertTrue(timeline.dots.allSatisfy { $0.x >= PlanTimeline.dotSize / 2 && $0.x <= width - PlanTimeline.dotSize / 2 })
            for (a, b) in zip(timeline.labels, timeline.labels.dropFirst()) {
                XCTAssertGreaterThanOrEqual(b.x - a.x, PlanTimeline.labelSpacing, "Day labels never overlap")
            }
        }
    }

    // MARK: VoiceOver

    func testTimelineVoiceOverSummary() {
        let steps = [
            step(1, source("Sunday", due: at("2026-12-07T07:50:00Z"))),
            step(2, source("Monday", due: at("2026-12-08T07:50:00Z"))),
            step(3, source("Later", due: at("2026-12-12T01:00:00Z"))),
            step(4, source("No date", due: nil)),
        ]
        XCTAssertEqual(PlanTimeline.spokenSummary(steps: steps, now: now, locale: locale),
                       "Deadlines: step 1 Sunday, step 2 Monday, step 3 Friday December 11. Step 4 has no date.")
        let more = [
            step(1, source("Today", due: at("2026-12-03T01:00:00Z"))),
            step(2, source("Late", due: at("2026-10-26T15:00:00Z"), pastDue: true)),
            step(3, source("A", due: nil)),
            step(4, source("B", due: nil)),
        ]
        XCTAssertEqual(PlanTimeline.spokenSummary(steps: more, now: now, locale: locale),
                       "Deadlines: step 1 today, step 2 past due October 26. Steps 3 and 4 have no date.")
        XCTAssertEqual(PlanStepCard.accessibilityHeader(step(1, source("Student Evaluations", due: nil))), "Step 1, FICT 101, Student Evaluations")
    }

    // MARK: Done-when box contrast

    func testDoneWhenTextReachesAAContrast() {
        func luminance(_ hex: Int) -> Double {
            func channel(_ value: Int) -> Double {
                let c = Double(value) / 255
                return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel((hex >> 16) & 255) + 0.7152 * channel((hex >> 8) & 255) + 0.0722 * channel(hex & 255)
        }
        func contrast(_ a: Int, _ b: Int) -> Double {
            let (l1, l2) = (luminance(a), luminance(b))
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }
        // The box sits on the surface; its tint is opaque.
        XCTAssertGreaterThanOrEqual(contrast(WorkspacePalette.inkHex.light, WorkspacePalette.successTintHex.light), 4.5)
        XCTAssertGreaterThanOrEqual(contrast(WorkspacePalette.inkHex.dark, WorkspacePalette.successTintHex.dark), 4.5)
        XCTAssertGreaterThanOrEqual(contrast(WorkspacePalette.warningTextHex.light, WorkspacePalette.warningTintHex.light), 4.5)
        XCTAssertGreaterThanOrEqual(contrast(WorkspacePalette.warningTextHex.dark, WorkspacePalette.warningTintHex.dark), 4.5)
        XCTAssertGreaterThanOrEqual(contrast(WorkspacePalette.successGlyphHex.light, WorkspacePalette.successTintHex.light), 3)
        XCTAssertGreaterThanOrEqual(contrast(WorkspacePalette.successGlyphHex.dark, WorkspacePalette.successTintHex.dark), 3)
    }
}
