import AppKit
import SwiftUI

struct ConnectionsOverview: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var elevenLabs: ElevenLabsCredentials
    @State private var statuses: [UniversitySource: ConnectionStatus] = [:]
    @State private var managing: Destination?
    @State private var refreshID = UUID()

    private let accounts: [UniversitySource] = [.canvas, .drive, .gmail, .calendar]

    private enum Destination: Hashable, Identifiable {
        case university(UniversitySource), elevenLabs
        var id: Self { self }
    }

    init(model: WorkspaceModel) {
        self.model = model
        self.elevenLabs = .forLibrary(model.rootURL)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Connections").workspacePageTitle()

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("University accounts").font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button("Refresh Status", systemImage: "arrow.clockwise") { refreshID = UUID() }
                            .help("Reread the account settings saved for this library")
                    }
                    VStack(spacing: 0) {
                        ForEach(accounts) { service in
                            if service != accounts.first { Divider().padding(.leading, 64) }
                            connectionRow(service.rawValue, symbol: service.symbol, status: statuses[service]) {
                                managing = .university(service)
                            }
                        }
                    }
                    .workspacePanel()
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Lecture transcription").font(.headline).accessibilityAddTraits(.isHeader)
                    connectionRow("ElevenLabs", symbol: "waveform.and.mic", status: elevenLabs.status) {
                        managing = .elevenLabs
                    }
                    .workspacePanel()
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Class resources").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("Save Gradescope, Piazza, or Zoom links to a class, import a Gradescope PDF, or look up a course in the UCI Registrar.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if model.visibleClassGroups.contains(where: { !$0.classes.isEmpty }) {
                        Menu("Open for Class…") {
                            ForEach(model.visibleClassGroups.filter { !$0.classes.isEmpty }) { group in
                                Section(group.title) {
                                    ForEach(group.classes) { course in
                                        Button([course.displayLabel, course.section].filter { !$0.isEmpty }.joined(separator: " · ")) {
                                            model.selection = .classDetail(course.id)
                                            model.presentedEditor = .universityServices(classID: course.id, source: .campus)
                                        }
                                    }
                                }
                            }
                        }.fixedSize()
                    } else {
                        Button("New Class…") { model.presentedEditor = .newClass }
                    }
                }
            }
            .workspacePage()
        }
        .navigationTitle("Connections")
        .task(id: refreshID) { await refreshUniversityAccounts() }
        .task(id: refreshID) { await elevenLabs.refreshStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshID = UUID() }
        .sheet(item: $managing, onDismiss: { refreshID = UUID() }) { destination in
            switch destination {
            case .university(let service):
                UniversityConnectionManager(service: service, model: model, onChange: {
                    refreshID = UUID()
                    if service == .canvas { model.syncCanvasNow() }
                })
            case .elevenLabs:
                ElevenLabsConnectionSheet(credentials: elevenLabs)
            }
        }
    }

    private func connectionRow(_ name: String, symbol: String, status: ConnectionStatus?,
                               manage: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(WorkspacePalette.accent)
                .frame(width: 36, height: 36)
                .background(WorkspacePalette.tintSurface, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline)
                Label(status?.label ?? "Reading status…", systemImage: statusSymbol(status))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 10)
            Button(status?.isConfigured == true ? "Manage…" : "Set Up…", action: manage)
                .accessibilityLabel("Manage \(name) connection")
                .disabled(status == nil)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }

    private func statusSymbol(_ status: ConnectionStatus?) -> String {
        switch status {
        case .verified: "checkmark.circle"
        case .checkFailed, .unavailable: "exclamationmark.circle"
        case .saved, .accountReadRestricted: "key"
        default: "circle"
        }
    }

    private func refreshUniversityAccounts() async {
        let credentials = UniversityCredentials.forLibrary(model.rootURL)
        for service in accounts {
            guard !Task.isCancelled else { return }
            let status = await ConnectionStatus.readAsync(service, credentials: credentials)
            guard !Task.isCancelled else { return }
            statuses[service] = status
        }
    }
}

private extension UniversitySource {
    var symbol: String {
        switch self {
        case .canvas: "graduationcap"
        case .drive: "externaldrive"
        case .gmail: "envelope"
        case .calendar: "calendar"
        case .campus: "building.columns"
        }
    }
}
