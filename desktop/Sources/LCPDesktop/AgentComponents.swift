import AppKit
import SwiftUI
import LCPContextCore

// Build 122: pieces Chat and the Planner share. Chat's request flow, streaming and saving are
// unchanged; only these views are common.

/// "Connect an AI service": shown when no AI service is set up.
struct AgentProviderSetupCard<Accessory: View>: View {
    /// What the service is for, e.g. "start a chat" or "make plans".
    let purpose: String
    /// Chat's empty page fills the add button; the Planner keeps Generate Plan as its one filled button.
    var prominentAdd = false
    let addProvider: () -> Void
    let openConnections: () -> Void
    @ViewBuilder var accessory: Accessory

    static func message(purpose: String) -> String {
        "To \(purpose), connect an AI service with your own API key. LCP keeps the key in your Mac's Keychain."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Connect an AI service", systemImage: "point.3.connected.trianglepath.dotted")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(Self.message(purpose: purpose))
                .font(.callout)
                .foregroundStyle(WorkspacePalette.muted)
                .fixedSize(horizontal: false, vertical: true)
            accessory
            HStack(spacing: 10) {
                if prominentAdd {
                    Button("Add AI Service…", systemImage: "key", action: addProvider).buttonStyle(.accentProminent)
                } else {
                    Button("Add AI Service…", systemImage: "key", action: addProvider).buttonStyle(.bordered)
                }
                Button("Open Connections", systemImage: "arrow.right", action: openConnections).buttonStyle(.bordered)
            }
        }
    }
}

extension AgentProviderSetupCard where Accessory == EmptyView {
    init(purpose: String, prominentAdd: Bool = false, addProvider: @escaping () -> Void, openConnections: @escaping () -> Void) {
        self.init(purpose: purpose, prominentAdd: prominentAdd, addProvider: addProvider, openConnections: openConnections) { EmptyView() }
    }
}

/// A running request's phase and elapsed time. `.capsule` is Chat's header pill; `.inline` sits
/// beside the Planner's Stop button. VoiceOver hears the phase, not the ticking seconds.
struct AgentRunStatus: View {
    enum Style { case capsule, inline }
    let label: String
    let startedAt: Date
    var style: Style = .inline

    var body: some View {
        TimelineView(.periodic(from: style == .capsule ? .now : startedAt, by: 1)) { timeline in
            let elapsed = AgentElapsed.label(timeline.date.timeIntervalSince(startedAt))
            switch style {
            case .capsule:
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(label).font(.caption.weight(.semibold))
                    Text(elapsed).font(.caption.monospacedDigit()).foregroundStyle(WorkspacePalette.muted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(WorkspacePalette.tintSurface, in: Capsule())
                .overlay { Capsule().strokeBorder(WorkspacePalette.line.opacity(0.75)) }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(label), \(elapsed)")
            case .inline:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(label).font(.callout)
                    Text(elapsed).font(.callout.monospacedDigit()).foregroundStyle(WorkspacePalette.muted)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
            }
        }
    }
}

/// Stop for a running request, bound to Esc.
struct AgentStopButton: View {
    var help = "Stop (Esc)"
    let action: () -> Void

    var body: some View {
        Button("Stop", systemImage: "stop.fill", action: action)
            .buttonStyle(.bordered)
            .tint(.orange)
            .keyboardShortcut(.escape, modifiers: [])
            .help(help)
    }
}

/// An error next to the action that failed: callout text with a warning icon, selectable, with
/// Copy Error Details when there are details.
struct AgentErrorRow: View {
    let message: String
    var details: String?

    static func copy(_ details: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(details, forType: .string)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label {
                Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Spacer(minLength: 4)
            if let details {
                Button("Copy Error Details") { Self.copy(details) }
                    .controlSize(.small)
            }
        }
        .font(.callout)
        .foregroundStyle(WorkspacePalette.ink)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.45))
        }
    }
}

/// The sources an answer used, one label everywhere: "Sources used (N)", and "Couldn't use (N)"
/// for sources LCP couldn't open.
struct SourcesDisclosure: View {
    let citations: [SourceCitation]
    var omissions: [String] = []
    let open: (SourceCitation) -> Void

    static func title(count: Int) -> String { "Sources used (\(count))" }
    static func omissionsTitle(count: Int) -> String { "Couldn't use (\(count))" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup(Self.title(count: citations.count)) {
                FlowCitationLinks(citations: citations, open: open)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            }
            if !omissions.isEmpty {
                DisclosureGroup(Self.omissionsTitle(count: omissions.count)) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(omissions.enumerated()), id: \.offset) { _, note in
                            Text(note).font(.caption).foregroundStyle(WorkspacePalette.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
            }
        }
        .font(.callout)
    }
}
