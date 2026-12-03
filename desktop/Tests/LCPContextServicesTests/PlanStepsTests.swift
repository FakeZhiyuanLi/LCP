import Foundation
import XCTest
import LCPContextCore
@testable import LCPContextServices

/// Build 121: a plan's validated steps come from the same pass as its markdown, and the markdown
/// stays byte-identical to build 120. Fictional classes and sources only.
final class PlanStepsTests: XCTestCase {
    private static func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))! }
    private static let classID = id(900)

    private static func citation(_ n: Int, _ label: String) -> SourceCitation {
        SourceCitation(id: id(100 + n), classID: classID, sourceKind: "material", sourceID: id(200 + n), revisionID: id(300 + n),
                       payloadSHA256: String(repeating: String(n % 10), count: 64), label: label)
    }

    /// S1 due soon, S2 past due, S3 a reading, S4 undated, S5 and S6 later work, S7 a lecture.
    static let sources: [PlannerSource] = [
        PlannerSource(id: id(1), classLabel: "FICT 101", title: "Proof draft", kind: "assignment",
                      timing: "Due Sun, Dec 6, 2026 at 11:50 PM PST", progress: "Canvas: unsubmitted",
                      citation: citation(1, "Proof draft"), excerpt: "Write a direct proof that the sum of two even numbers is even.",
                      group: .thisWeek, dueLabel: "Sun 11:50 PM"),
        PlannerSource(id: id(2), classLabel: "FICT 202", title: "Narrator essay [draft]", kind: "assignment",
                      timing: "Due date passed · Mon, Oct 26, 2026 at 8:00 AM PDT", progress: "Canvas: unsubmitted",
                      citation: citation(2, "Narrator essay"), excerpt: "Compare the two narrators in the assigned stories.",
                      group: .pastDueOpen, isPastDue: true, dueLabel: "Oct 26", statusNote: "Not submitted"),
        PlannerSource(id: id(3), classLabel: "FICT 101", title: "Induction handout", kind: "material", timing: nil, progress: nil,
                      citation: citation(3, "Induction handout"), excerpt: "Induction proves a statement for every natural number."),
        PlannerSource(id: id(4), classLabel: "FICT 101", title: "Optional puzzle set", kind: "assignment",
                      timing: "No due date listed", progress: "Submission status unknown", citation: citation(4, "Optional puzzle set"),
                      excerpt: "", group: .optional, dueLabel: nil),
        PlannerSource(id: id(5), classLabel: "FICT 202", title: "Reading journal", kind: "assignment",
                      timing: "Due Fri, Dec 18, 2026 at 5:00 PM PST", progress: "Canvas: unsubmitted",
                      citation: citation(5, "Reading journal"), excerpt: "Record three quotations about memory.", group: .later),
        PlannerSource(id: id(6), classLabel: "FICT 202", title: "Peer review", kind: "assignment",
                      timing: "Due Sat, Dec 19, 2026 at 5:00 PM PST", progress: "Canvas: unsubmitted",
                      citation: citation(6, "Peer review"), excerpt: "Comment on two classmates' openings.", group: .later),
        PlannerSource(id: id(7), classLabel: "FICT 101", title: "Lecture on induction", kind: "transcript", timing: nil, progress: nil,
                      citation: citation(7, "Lecture on induction"), excerpt: "The base case anchors the chain of implications."),
    ]

    /// S1 not first (the first-deadline rule moves it), a duplicate, a step whose evidence isn't in the
    /// source, minutes outside 1-240, a supporting source, and more than five valid steps.
    static let reply = #"""
    {"steps":[
     {"source":"S2","action":"Outline the  comparison of the narrators.","why":"It is past due and still open.","doneWhen":"you have a three-point outline.","evidence":"Compare the two narrators","minutes":0},
     {"source":"S1","action":"Draft the proof with two named even numbers.","why":"It is due first.","doneWhen":"the proof has a clear final line.","evidence":"sum of two even numbers","minutes":30,"supportingSource":"S3"},
     {"source":"S2","action":"Duplicate step.","why":"Again.","doneWhen":"never.","evidence":"Compare the two narrators","minutes":10},
     {"source":"S5","action":"Pick three quotations.","why":"Made up.","doneWhen":"never.","evidence":"quotations about friendship","minutes":10},
     {"source":"S4","action":"Try the first puzzle.","why":"It is optional practice.","doneWhen":"one puzzle is solved.","evidence":"Optional puzzle set","minutes":300},
     {"source":"S7","action":"Summarize the base case idea.","why":"It supports the proof.","doneWhen":"you can state the base case.","evidence":"base case anchors the chain","minutes":15,"supportingSource":"S7"},
     {"source":"S6","action":"Comment on one opening.","why":"Early start.","doneWhen":"one comment is written.","evidence":"Comment on two classmates'","minutes":20},
     {"source":"S5","action":"Record one quotation about memory.","why":"Journal.","doneWhen":"one quotation is recorded.","evidence":"three quotations about memory","minutes":240}
    ]}
    """#

    // MARK: One pass

    func testTheMarkdownIsUnchangedFromBuild120() throws {
        XCTAssertEqual(StudyPlanResponse.render(Self.reply, sources: Self.sources), PlanStepsGolden.render120)
        let plan = try XCTUnwrap(StudyPlanResponse.renderPlan(Self.reply, sources: Self.sources))
        XCTAssertEqual(plan.text, PlanStepsGolden.render120)
        XCTAssertEqual(StudyPlanResponse.localPlan(Self.sources), PlanStepsGolden.localPlan120)
        XCTAssertEqual(StudyPlanResponse.localPlanResult(Self.sources).text, PlanStepsGolden.localPlan120)
    }

    func testStepsMatchTheHeadingsInCountOrderAndSources() throws {
        let plan = try XCTUnwrap(StudyPlanResponse.renderPlan(Self.reply, sources: Self.sources))
        // The first-deadline rule moved S1 first; the duplicate S2 and the made-up S5 quote were
        // dropped, and the five-step cap stopped before the second S5.
        XCTAssertEqual(plan.steps.map(\.number), [1, 2, 3, 4, 5])
        XCTAssertEqual(plan.steps.map(\.source.id), [1, 2, 4, 7, 6].map(Self.id))
        let headings = plan.text.components(separatedBy: "\n").filter { $0.hasPrefix("### ") }
        XCTAssertEqual(headings.count, plan.steps.count)
        for (heading, step) in zip(headings, plan.steps) {
            XCTAssertTrue(heading.hasPrefix("### \(step.number). "))
            XCTAssertTrue(heading.contains(step.source.title.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")))
        }
        let first = plan.steps[0]
        XCTAssertEqual(first.action, "Draft the proof with two named even numbers.")
        XCTAssertEqual(first.why, "It is due first.")
        XCTAssertEqual(first.doneWhen, "the proof has a clear final line.")
        XCTAssertEqual(first.minutes, 30)
        XCTAssertEqual(first.supportingTitle, "Induction handout")
        XCTAssertEqual(first.supportingCitation?.id, Self.id(103))
        XCTAssertEqual(first.source.dueLabel, "Sun 11:50 PM")
        XCTAssertEqual(plan.steps[1].source.isPastDue, true)
        XCTAssertEqual(plan.steps[1].source.statusNote, "Not submitted")
        XCTAssertEqual(plan.steps[1].action, "Outline the comparison of the narrators.", "Whitespace is normalized, not escaped")
        XCTAssertEqual(plan.steps[1].source.title, "Narrator essay [draft]")
        XCTAssertNil(plan.steps[3].supportingTitle, "A step can't support itself")
    }

    func testMinutesOutsideOneTo240AreDropped() throws {
        let plan = try XCTUnwrap(StudyPlanResponse.renderPlan(Self.reply, sources: Self.sources))
        XCTAssertEqual(plan.steps.map(\.minutes), [30, nil, nil, 15, 20], "0 and 300 are dropped")
        func minutes(_ value: Int) -> Int? {
            let reply = #"{"steps":[{"source":"S1","action":"A.","why":"B.","doneWhen":"C.","evidence":"sum of two even numbers","minutes":"# + String(value) + "}]}"
            return StudyPlanResponse.renderPlan(reply, sources: Self.sources)?.steps.first?.minutes
        }
        XCTAssertEqual(minutes(1), 1)
        XCTAssertEqual(minutes(240), 240)
        XCTAssertNil(minutes(241))
        XCTAssertNil(minutes(-5))
    }

    func testRejectedRepliesHaveNoSteps() {
        XCTAssertNil(StudyPlanResponse.renderPlan("not json", sources: Self.sources))
        // The first deadline (S1) must be in a general plan.
        let withoutS1 = #"{"steps":[{"source":"S5","action":"A.","why":"B.","doneWhen":"C.","evidence":"three quotations about memory"}]}"#
        XCTAssertNil(StudyPlanResponse.renderPlan(withoutS1, sources: Self.sources))
        XCTAssertNil(StudyPlanResponse.render(withoutS1, sources: Self.sources))
    }

    func testLocalPlanStepsFollowItsHeadings() {
        let local = StudyPlanResponse.localPlanResult(Self.sources)
        let steps = local.steps ?? []
        XCTAssertEqual(steps.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(steps.map(\.source.id), [1, 2, 3, 4].map(Self.id))
        XCTAssertEqual(steps[0].quote, "Write a direct proof that the sum of two even numbers is even.")
        XCTAssertNil(steps[0].action, "Coursework with instructions has only a Done-when line")
        XCTAssertEqual(steps[0].doneWhen, "you have drafted the requested work and checked it against the instructions above.")
        XCTAssertEqual(steps[2].action, "Write two practice questions using Induction handout, then answer them from memory.")
        XCTAssertEqual(steps[2].doneWhen, "you have checked both answers against the source and corrected any gaps.")
        XCTAssertNil(steps[3].quote)
        XCTAssertEqual(steps[3].action, "Draft the first part of Optional puzzle set and mark anything you still need to look up.")
        XCTAssertTrue(steps.allSatisfy { $0.minutes == nil && $0.why == nil && $0.supportingTitle == nil })
        let empty = StudyPlanResponse.localPlanResult([])
        XCTAssertNil(empty.steps, "With nothing to plan, the text explains why")
        XCTAssertEqual(empty.text, StudyPlanResponse.localPlan([]))
    }
}
