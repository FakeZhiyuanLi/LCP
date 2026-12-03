import SwiftUI
import LCPContextCore

/// Saved conversations across the entire library: the Chat page's saved-chats column
/// (formerly the Chat History page). Current drafts remain owned by ChatSession and
/// are intentionally omitted until the first reply saves a thread.
struct ChatHistoryView: View {
    @ObservedObject var model: WorkspaceModel
    var compact = false
    @State private var searchText = ""

    private var filteredThreads: [ChatThread] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.chatHistoryThreads }
        return model.chatHistoryThreads.filter { thread in
            let preview = thread.messages.last(where: { $0.role == .user })?.content ?? ""
            let scope = model.chatScopeLabel(for: thread)
            return [thread.title, scope, preview].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        if compact { column } else { page }
    }

    private var column: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Saved chats").font(.headline).accessibilityAddTraits(.isHeader)
                if !model.chatHistoryThreads.isEmpty {
                    Text("\(model.chatHistoryThreads.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(WorkspacePalette.accent)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(WorkspacePalette.tintSurface, in: Capsule())
                }
                Spacer()
                Button { model.chatHistoryShown = false } label: { Image(systemName: "sidebar.right") }
                    .buttonStyle(.borderless)
                    .help("Hide saved chats")
                    .accessibilityLabel("Hide saved chats")
            }
            .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkspacePalette.muted).accessibilityHidden(true)
                TextField("Search saved chats", text: $searchText).textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).accessibilityLabel("Clear saved chat search")
                }
            }
            .padding(.horizontal, 9).frame(height: 28)
            .background(WorkspacePalette.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspacePalette.line).allowsHitTesting(false) }
            .padding(.horizontal, 14).padding(.bottom, 10)
            ScrollView {
                if filteredThreads.isEmpty {
                    Text(searchText.isEmpty
                         ? "Start a class or university chat. Once the first response is saved, it appears here."
                         : "No matching chats.")
                        .font(.callout).foregroundStyle(WorkspacePalette.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(filteredThreads) { thread in
                            ChatHistoryRow(model: model, thread: thread, compact: true)
                        }
                    }
                    .padding(.horizontal, 12).padding(.bottom, 12)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(WorkspacePalette.canvas)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Saved chats")
        .accessibilityIdentifier("chat-history")
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                if filteredThreads.isEmpty {
                    emptyState
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredThreads) { thread in
                            ChatHistoryRow(model: model, thread: thread)
                        }
                    }
                }
            }
            .workspacePage()
        }
        .background(WorkspacePalette.canvas)
        .searchable(text: $searchText, placement: .toolbar, prompt: "Search saved chats")
        .accessibilityIdentifier("chat-history")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Chat History").workspacePageTitle()
                if !model.chatHistoryThreads.isEmpty {
                    Text("\(model.chatHistoryThreads.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(WorkspacePalette.accent)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(WorkspacePalette.tintSurface, in: Capsule())
                }
            }
            Text("Browse saved conversations from your classes and university context. Select a chat to continue where you left off.")
                .font(.callout)
                .foregroundStyle(WorkspacePalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: searchText.isEmpty ? "bubble.left.and.bubble.right" : "magnifyingglass")
                .font(.system(size: 25, weight: .medium))
                .foregroundStyle(WorkspacePalette.accent)
                .accessibilityHidden(true)
            Text(searchText.isEmpty ? "No saved chats yet" : "No matching chats")
                .font(.title2.weight(.semibold))
            Text(searchText.isEmpty
                 ? "Start a class or university chat. Once the first response is saved, it will appear here."
                 : "Try a different title, class, or phrase from the conversation.")
                .foregroundStyle(WorkspacePalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
    }
}

private struct ChatHistoryRow: View {
    @ObservedObject var model: WorkspaceModel
    let thread: ChatThread
    var compact = false
    @State private var hovered = false

    private var preview: String {
        let message = thread.messages.last(where: { $0.role == .user }) ?? thread.messages.last
        let value = message?.content.trimmingCharacters(in: .whitespacesAndNewlines) ?? "No messages"
        return value.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    private var turnCount: Int {
        let count = thread.messages.filter { $0.role == .user }.count
        return count > 0 ? count : (thread.messages.count + 1) / 2
    }

    private var enrollment: ClassEnrollment? {
        guard let classID = thread.classID else { return nil }
        return model.state.classes.first(where: { $0.id == classID })
    }

    var body: some View {
        Button {
            _ = model.openChatHistoryThread(thread)
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: thread.classID == nil ? "building.columns" : "book.closed")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(model.classColor(for: thread.classID).map(WorkspacePalette.classDot) ?? WorkspacePalette.accent)
                    .frame(width: 34, height: 34)
                    .background(WorkspacePalette.tintSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(thread.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(WorkspacePalette.ink)
                            .lineLimit(1)
                        if enrollment?.archived == true {
                            Text("Archived")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(WorkspacePalette.muted)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(WorkspacePalette.canvas, in: Capsule())
                        }
                    }
                    HStack(spacing: 7) {
                        if let color = model.classColor(for: thread.classID) {
                            Circle().fill(WorkspacePalette.classDot(color)).frame(width: 7, height: 7).accessibilityHidden(true)
                        }
                        Text(compact ? (enrollment?.shortLabel ?? model.chatScopeLabel(for: thread)) : model.chatScopeLabel(for: thread))
                        Text("·")
                        Text(compact ? thread.updatedAt.formatted(.dateTime.month(.abbreviated).day())
                                     : thread.updatedAt.formatted(date: .abbreviated, time: .shortened))
                        if !compact {
                            Text("·")
                            Text("\(turnCount) \(turnCount == 1 ? "turn" : "turns")")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(WorkspacePalette.muted)
                    .lineLimit(1)
                    Text(preview)
                        .font(compact ? .caption : .callout)
                        .foregroundStyle(WorkspacePalette.muted)
                        .lineLimit(compact ? 1 : 2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WorkspacePalette.muted)
                    .padding(.top, 9)
                    .accessibilityHidden(true)
            }
            .padding(compact ? 11 : 15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovered ? WorkspacePalette.tintSurface : WorkspacePalette.surface,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(hovered ? WorkspacePalette.accent : WorkspacePalette.line)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Open \(thread.title) in \(model.chatScopeLabel(for: thread))")
        .accessibilityLabel("\(thread.title), \(model.chatScopeLabel(for: thread))")
        .accessibilityValue("Updated \(thread.updatedAt.formatted(date: .abbreviated, time: .shortened)). \(turnCount) \(turnCount == 1 ? "turn" : "turns")")
    }
}
