import Foundation
import LCPContextCore
import LCPContextServices

/// Build 130: a note's page icon, its title placeholder and its counts.
enum NotePageText {
    /// A page icon is the title's leading emoji and a space ("🧪 Lab plan"), so it stays plain text.
    static func split(_ title: String) -> (icon: String?, text: String) {
        guard let first = title.first, first.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x2000) }) else {
            return (nil, title)
        }
        let rest = title.dropFirst()
        guard rest.isEmpty || rest.first == " " else { return (nil, title) }
        return (String(first), String(rest.dropFirst()))
    }

    static func join(icon: String?, text: String) -> String {
        guard let icon, !icon.isEmpty else { return text }
        return icon + " " + text
    }

    /// What the Notes list shows: the title, or a grey "Untitled" when there isn't one.
    static func listTitle(_ title: String) -> (text: String, placeholder: Bool) {
        let text = split(title).text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text == "Untitled" ? ("Untitled", true) : (text, false)
    }

    /// Words and characters of the note's readable text (markup left out).
    static func counts(_ body: String) -> (words: Int, characters: Int) {
        var plain = NoteInline.plainText(body)
        for pattern in [#"(?m)^\s*(#{1,6}|[-*+]( \[[ xX]\])?|\d+[.)]|>( \[![A-Z]+\][-+]?)?)\s+"#, #"`{3}.*$"#, #"\$[^$]*\$"#] {
            plain = plain.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        var words = 0
        plain.enumerateSubstrings(in: plain.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in words += 1 }
        let characters = plain.filter { !$0.isWhitespace }.count
        return (words, characters)
    }
}

extension WorkspaceModel {
    func isTrashed(_ id: UUID) -> Bool { state.trashedActivityIDs?.contains(id) == true }

    /// The class's notes, not in Trash.
    func notesInClass(_ classID: UUID) -> [ActivityEntry] {
        let trashed = Set(state.trashedActivityIDs ?? [])
        return state.activities.filter { $0.classID == classID && !trashed.contains($0.id) }
    }

    func trashedNotes(in classID: UUID) -> [ActivityEntry] {
        let trashed = Set(state.trashedActivityIDs ?? [])
        return state.activities.filter { $0.classID == classID && trashed.contains($0.id) }
    }

    /// Move to Trash: a soft delete. The note and every revision stay, so citations still resolve.
    func trashNote(_ id: UUID) {
        if let classID = state.activities.first(where: { $0.id == id })?.classID, notes.current[classID]?.noteID == id {
            notes.leave(classID: classID)
            notes.close(classID: classID)
        }
        mutate { state in
            var trashed = state.trashedActivityIDs ?? []
            if !trashed.contains(id) { trashed.append(id) }
            state.trashedActivityIDs = trashed
        }
    }

    func restoreNote(_ id: UUID) {
        mutate { state in
            state.trashedActivityIDs?.removeAll { $0 == id }
            if state.trashedActivityIDs?.isEmpty == true { state.trashedActivityIDs = nil }
        }
    }

    /// Duplicate: a new note in the same class with the same text and sources.
    @discardableResult
    func duplicateNote(_ id: UUID) -> UUID? {
        guard let original = state.activities.first(where: { $0.id == id }) else { return nil }
        let copy = ActivityEntry(classID: original.classID, kind: original.kind, title: NotePageText.join(icon: NotePageText.split(original.title).icon,
                                 text: NotePageText.split(original.title).text + " (copy)"), body: original.body, eventAt: original.eventAt,
                                 citations: original.citations, agentIdentity: original.agentIdentity, inputContextManifest: original.inputContextManifest)
        mutate { $0.activities.append(copy) }
        return state.activities.contains { $0.id == copy.id } ? copy.id : nil
    }

    /// Moves a note to another class. A note's revision history belongs to its class, so the move
    /// makes a new note there with the same text and moves the original to Trash (its revisions stay).
    /// Refused for a note with citations: they belong to their class. Returns the new note's id.
    @discardableResult
    func moveNote(_ id: UUID, to classID: UUID) throws -> UUID {
        guard let entry = state.activities.first(where: { $0.id == id }) else { throw DesktopUIError.message("This note is no longer in the library.") }
        guard entry.classID != classID else { return id }
        guard entry.citations.isEmpty, entry.inputContextManifest?.isEmpty ?? true else {
            throw DesktopUIError.message("This note has citations to sources in its class, and citations belong to their class, so it can't move. Remove its sources first, or copy its text into a note in the other class.")
        }
        if notes.current[entry.classID]?.noteID == id { notes.leave(classID: entry.classID); notes.close(classID: entry.classID) }
        let moved = ActivityEntry(classID: classID, kind: entry.kind, title: entry.title, body: entry.body, eventAt: entry.eventAt,
                                  agentIdentity: entry.agentIdentity, inputContextManifest: entry.inputContextManifest)
        mutate { state in
            state.activities.append(moved)
            var trashed = state.trashedActivityIDs ?? []
            if !trashed.contains(id) { trashed.append(id) }
            state.trashedActivityIDs = trashed
        }
        if let message = errorMessage { errorMessage = nil; throw DesktopUIError.message(message) }
        return moved.id
    }
}

extension WorkspaceModel {
    /// Build 131: the media source for a class's notes (one per class, kept while the app runs).
    func noteMedia(for classID: UUID) -> NoteMediaLibrary {
        if let existing = NoteMediaLibrary.shared[classID], existing.model === self { return existing }
        let library = NoteMediaLibrary(model: self, classID: classID, fetcher: NoteMediaLibrary.previewFetcher ?? NoteBookmarkFetcher())
        NoteMediaLibrary.shared[classID] = library
        return library
    }
}

extension WorkspaceModel {
    /// Build 132: AI for an open note — the class's providers and context, and provenance recorded
    /// on the note's next revision. One per open note.
    func noteAI(for document: NoteDocument) -> NoteAIEnvironment {
        if let existing = NoteAIEnvironment.shared[document.id], existing.rootURL == rootURL { existing.providers = agentProviders; return existing }
        let environment = NoteAIEnvironment(classID: document.classID, providers: agentProviders, rootURL: rootURL, repository: repository)
        environment.noteTitle = { [weak document] in document?.title ?? "" }
        environment.recordAssist = { [weak document] assist in document?.recordAIAssist(assist) }
        NoteAIEnvironment.shared[document.id] = environment
        return environment
    }
}
