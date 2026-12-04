import AppKit
import PDFKit
import UniformTypeIdentifiers
import LCPContextCore
import LCPContextServices

/// Build 128: a note typeset to PDF with the same renderer as the read view — headings, lists,
/// to-dos, tables, callouts, code, toggles (open) and math. Citations print as their labels with
/// the source's title; no lcp:// link or local path is ever printed.
@MainActor
enum NotePDF {
    static let margin: CGFloat = 54

    /// Letter in North America and a few other regions, A4 elsewhere.
    nonisolated static func paperSize(for locale: Locale = .current) -> NSSize {
        let letter: Set<String> = ["US", "CA", "MX", "PH", "CL", "CO", "VE", "CR", "GT", "PA", "PR", "DO", "SV", "NI", "BZ"]
        let region = locale.region?.identifier ?? "US"
        return letter.contains(region) ? NSSize(width: 612, height: 792) : NSSize(width: 595.28, height: 841.89)
    }

    /// The body as it prints: each mention becomes "label · source title" (not a link).
    static func printableBody(_ body: String, title: (SourceCitation) -> String?) -> String {
        NoteCitations.replacingMentions(in: body) { mention in
            let label = mention.label.isEmpty ? "Source" : mention.label
            guard let source = title(mention.citation), !source.isEmpty, !label.localizedCaseInsensitiveContains(source) else { return "*\(label)*" }
            return "*\(label) · \(source)*"
        }
        // No lcp:// link is printed; a lecture embed (drawn as a labelled box) keeps its link so it's recognised.
        .replacingOccurrences(of: "lcp://recording/", with: "lcp-recording-embed/")
        .replacingOccurrences(of: "lcp://", with: "")
        .replacingOccurrences(of: "lcp-recording-embed/", with: "lcp://recording/")
    }

    /// A short title for a cited source, for print.
    static func sourceTitle(_ citation: SourceCitation, in state: ContextState) -> String? {
        switch citation.sourceKind {
        case "material":
            if let item = state.coursework.first(where: { $0.sourceCitation?.sourceID == citation.sourceID }) { return "Canvas \(item.kind)" }
            return state.materials.first { $0.id == citation.sourceID }?.title
        case "transcript":
            return state.recordings.first { $0.id == citation.sourceID }.map { "Lecture " + ($0.filename as NSString).deletingPathExtension }
        case "activity":
            return state.activities.first { $0.id == citation.sourceID }.map { "Note “\($0.title)”" }
        default: return nil
        }
    }

    /// PDF data for a note, paginated.
    static func render(title: String, subtitle: String, body: String, paper: NSSize = paperSize(), media: NoteMediaSource? = nil) -> Data {
        let width = paper.width - margin * 2
        let view = NoteTextView.make(readOnly: true, baseSize: 11.5)
        view.media = media
        view.appearance = NSAppearance(named: .aqua)
        let header = "# " + (title.isEmpty ? "Untitled" : title.replacingOccurrences(of: "\n", with: " ")) + "\n" + subtitle + "\n\n"
        view.textContainer?.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        view.frame = NSRect(x: 0, y: 0, width: width, height: 100)
        view.noteLayout.allowsNonContiguousLayout = false
        view.load(header + body)
        view.stylingFrozen = true
        view.noteLayout.ensureLayout(for: view.textContainer!)
        let height = view.noteLayout.usedRect(for: view.textContainer!).height
        view.isVerticallyResizable = false
        view.frame = NSRect(x: 0, y: 0, width: width, height: max(height, 10))
        // A print job that saves a PDF (paginated by the text view), to a private temporary file.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-note-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let info = NSPrintInfo(dictionary: [.jobSavingURL: temporary])
        info.jobDisposition = .save
        info.paperSize = paper
        info.topMargin = margin; info.bottomMargin = margin; info.leftMargin = margin; info.rightMargin = margin
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isVerticallyCentered = false
        info.isHorizontallyCentered = false
        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        guard operation.run() else { return Data() }
        return (try? Data(contentsOf: temporary)) ?? Data()
    }

    static func data(for document: NoteDocument, in model: WorkspaceModel) -> Data {
        let state = model.state
        let course = state.classes.first { $0.id == document.classID }
        let meta = [course?.displayLabel, NoteKinds.title(document.kind), document.eventAt.formatted(date: .long, time: .shortened)]
            .compactMap { $0 }.joined(separator: " · ")
        let body = printableBody(document.body) { sourceTitle($0, in: state) }
        return render(title: document.title, subtitle: "*\(meta)*", body: body, media: model.noteMedia(for: document.classID))
    }
}

extension WorkspaceModel {
    /// "Export as PDF…" for an open note.
    func exportNotePDF(_ document: NoteDocument) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let name = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = (name.isEmpty ? "Untitled" : name).replacingOccurrences(of: "/", with: "-") + ".pdf"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try NotePDF.data(for: document, in: self).write(to: url, options: .atomic)
            notice = "Exported “\(url.lastPathComponent)”."
        } catch { errorMessage = "The PDF couldn't be saved. \(error.localizedDescription)" }
    }

    /// File ▸ Export Note as PDF…: the note open in the selected class.
    func exportCurrentNotePDF() {
        guard let classID = selectedClassID, let document = notes.current[classID] else { return }
        exportNotePDF(document)
    }
}
