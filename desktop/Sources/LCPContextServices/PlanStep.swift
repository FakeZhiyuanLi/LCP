import Foundation
import LCPContextCore

/// One validated step of a plan, from the same pass that writes the plan's markdown. LCP supplies
/// the class, title, dates, status and links (through `source`); the model supplies the wording.
/// Text is plain (not markdown-escaped).
public struct PlanStep: Equatable, Sendable, Identifiable {
    public let number: Int
    public let source: PlannerSource
    /// The model's action. LCP's own plan has none for coursework with instructions.
    public let action: String?
    public let why: String?
    public let doneWhen: String
    /// A suggested work block, 1-240 minutes.
    public let minutes: Int?
    /// LCP's own plan quotes the source's instructions.
    public let quote: String?
    public let supportingTitle: String?
    public let supportingCitation: SourceCitation?

    public var id: Int { number }

    public init(number: Int, source: PlannerSource, action: String?, why: String?, doneWhen: String, minutes: Int?,
                quote: String? = nil, supportingTitle: String?, supportingCitation: SourceCitation?) {
        self.number = number; self.source = source; self.action = action; self.why = why; self.doneWhen = doneWhen
        self.minutes = minutes; self.quote = quote; self.supportingTitle = supportingTitle; self.supportingCitation = supportingCitation
    }
}
