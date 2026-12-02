import Foundation
import LCPContextCore
import LCPContextServices

/// A class material whose title or original filename matches the class search. It covers
/// materials without extracted text (a scanned PDF, an unsupported file), which text search can't.
struct MaterialNameMatch: Identifiable, Equatable {
    var id: UUID { materialID }
    let materialID: UUID
    let title: String
    let filename: String
    /// "PDF", "DOCX", "Web link"…
    let typeLabel: String
    /// "Canvas", "Imported"…
    let sourceLabel: String
    /// True when only the filename matched (the title didn't).
    let matchedFilename: Bool
    /// Opens the current revision with Read: its text when extracted, else its original.
    let citation: SourceCitation
}

extension WorkspaceModel {
    /// Title matches first, then filename-only matches, each alphabetical. Every word of the
    /// query must appear (case and accents ignored).
    func materialNameMatches(classID: UUID, query: String) -> [MaterialNameMatch] {
        let words = query.lowercased().folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }
        func matches(_ text: String) -> Bool {
            let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            return words.allSatisfy { folded.contains($0) }
        }
        let revisions = Dictionary(state.materialRevisions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let scope = searchMaterialsOnly ? searchSelectedMaterialIDs : nil
        var titleMatches: [MaterialNameMatch] = [], filenameMatches: [MaterialNameMatch] = []
        for material in state.materials where material.classID == classID && (scope?.contains(material.id) ?? true) {
            guard let revision = material.currentRevisionID.flatMap({ revisions[$0] }) else { continue }
            let byTitle = matches(material.title)
            guard byTitle || matches(revision.originalFilename) else { continue }
            let match = MaterialNameMatch(
                materialID: material.id, title: material.title, filename: revision.originalFilename,
                typeLabel: Self.materialTypeLabel(material, revision: revision),
                sourceLabel: revision.importedSource?.provider ?? material.origin.capitalized,
                matchedFilename: !byTitle,
                citation: SourceCitation(classID: material.classID, sourceKind: "material", sourceID: material.id, revisionID: revision.id,
                                         payloadSHA256: revision.text?.sha256 ?? revision.original.sha256,
                                         label: "\(material.title) · revision \(revision.sequence)"))
            if byTitle { titleMatches.append(match) } else { filenameMatches.append(match) }
        }
        let byTitle: (MaterialNameMatch, MaterialNameMatch) -> Bool = { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return titleMatches.sorted(by: byTitle) + filenameMatches.sorted(by: byTitle)
    }

    static func materialTypeLabel(_ material: SourceMaterial, revision: MaterialRevision?) -> String {
        if material.kind == MaterialService.webLinkKind { return "Web link" }
        let suffix = ((revision?.originalFilename ?? "") as NSString).pathExtension.uppercased()
        return suffix.isEmpty ? material.kind.capitalized : suffix
    }
}

/// How a text search result reads: the lecture's human name or the material's title, with
/// filenames and job IDs kept for a tooltip.
struct SearchResultPresentation: Equatable {
    static let snippetLineLimit = 3

    let title: String
    let subtitle: String
    let snippet: String
    /// Filenames, job IDs and source facts: shown on hover, not in the row.
    let details: [String]

    init(_ result: ContextSearchResult, state: ContextState, includesClass: Bool) {
        let citation = result.citation
        var title = result.title
        var subtitle: String
        var details: [String] = []
        switch citation.sourceKind {
        case "transcript":
            if let recording = state.recordings.first(where: { $0.id == citation.sourceID }) {
                title = LectureRowPresentation.title(for: recording)
                details.append(recording.filename)
            }
            subtitle = "Lecture"
            if let open = citation.label.lastIndex(of: "["), let close = citation.label.lastIndex(of: "]"), open < close {
                let timing = citation.label[citation.label.index(after: open)..<close]
                let start = timing.split(separator: "–").first.map(String.init) ?? String(timing)
                if !start.isEmpty { subtitle += " · \(start)" }
            }
        case "material":
            let material = state.materials.first { $0.id == citation.sourceID }
            title = material?.title ?? result.title
            subtitle = "Material"
            switch citation.locator {
            case .page(let page): subtitle += " · page \(page)"
            case .section(let section) where !section.isEmpty: subtitle += " · \(section)"
            default: break
            }
            if let revision = state.materialRevisions.first(where: { $0.id == citation.revisionID }), !revision.originalFilename.isEmpty {
                details.append(revision.originalFilename)
            }
        default:
            subtitle = "Note"
        }
        if !result.provenance.isEmpty { details.append(result.provenance) }
        if includesClass, let course = state.classes.first(where: { $0.id == citation.classID }) {
            title = "\(course.shortLabel) · \(title)"
        }
        self.title = title
        self.subtitle = subtitle
        snippet = result.excerpt
        self.details = details
    }
}
