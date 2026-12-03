import SwiftUI
import AppKit
import LCPContextCore
import LCPContextServices

/// Settings: General, Classes, Accounts and Agents (formerly eight tabs).
struct DesktopSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    /// Synthetic previews only (`--demo` with `--preview-settings-height N`): a taller window, so a
    /// capture shows sections further down.
    static var previewHeight: CGFloat? {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--demo"), let index = arguments.firstIndex(of: "--preview-settings-height"),
              arguments.indices.contains(index + 1), let value = Double(arguments[index + 1]) else { return nil }
        return CGFloat(value)
    }
    var body: some View {
        TabView(selection: $model.settingsTab) {
            GeneralSettingsTab(model: model, updates: AppUpdater.shared)
                .tabItem { Label(SettingsTab.general.title, systemImage: SettingsTab.general.symbol) }
                .tag(SettingsTab.general)
            ClassesSettingsTab(model: model)
                .tabItem { Label(SettingsTab.classes.title, systemImage: SettingsTab.classes.symbol) }
                .tag(SettingsTab.classes)
            AccountsSettingsTab(model: model)
                .tabItem { Label(SettingsTab.accounts.title, systemImage: SettingsTab.accounts.symbol) }
                .tag(SettingsTab.accounts)
            AgentAccessSettingsTab(model: model)
                .tabItem { Label(SettingsTab.agents.title, systemImage: SettingsTab.agents.symbol) }
                .tag(SettingsTab.agents)
        }
        .tint(WorkspacePalette.accent)
        .scrollContentBackground(.hidden)
        .background(WorkspacePalette.canvas)
        .disabled(model.libraryTransfer == .restore)
        .frame(width: 700, height: Self.previewHeight ?? 600)
    }
}

/// Library, Backup and Recovery, and Updates.
private struct GeneralSettingsTab: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var updates: AppUpdater

    var body: some View {
        let state = updates.settingsState(recording: model.holdsCaptureLease)
        Form {
            Section(SettingsSection.appearance.title) {
                Picker("Appearance", selection: Binding(get: { model.appearancePreference }, set: { model.appearancePreference = $0 })) {
                    ForEach(AppAppearance.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text("Match System follows your Mac. Light and Dark apply to every LCP window right away.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(SettingsSection.library.title) {
                LabeledContent("Location") { Text(model.rootURL.path).font(.caption).textSelection(.enabled) }
                Button("Show Library in Finder") { NSWorkspace.shared.open(model.rootURL) }
                DisclosureGroup("Details") {
                    LabeledContent("Schema", value: String(model.state.schemaVersion))
                    LabeledContent("Repository Revision", value: String(model.state.revision))
                }
                Text("Originals are kept apart from the versioned library, and opening LCP never starts recording or networking.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(SettingsSection.backupAndRecovery.title) {
                HStack { Button("Back Up Library…") { model.exportBackup() }; Button("Restore Verified Backup…") { model.chooseRestore() } }
                    .disabled(model.libraryTransfer != nil)
                Text("Backups keep notes, originals and citations; choose Include linked lecture audio to keep recordings too.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(SettingsSection.updates.title) {
                LabeledContent("Installed", value: state.version)
                    .accessibilityIdentifier("updates-version")
                LabeledContent("Last checked", value: state.lastCheck)
                    .accessibilityIdentifier("updates-last-check")
                HStack {
                    Button("Check Now", systemImage: "arrow.down.circle") {
                        updates.checkNow(recording: model.holdsCaptureLease)
                    }
                    .disabled(!state.canCheckNow)
                    .help("If local updates already have this build ready, use Restart to Update instead.")
                    .accessibilityIdentifier("updates-check-now")
                    if let note = state.note {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle("Check automatically", isOn: Binding(get: { updates.checksAutomatically },
                                                            set: { updates.checksAutomatically = $0 }))
                    .disabled(updates.updater == nil)
                Toggle("Receive test builds", isOn: $updates.receiveTestBuilds)
                    .disabled(updates.updater == nil)
                    .help("Test builds arrive before the stable channel. Turn this off to return to stable builds with the next stable release.")
                Text("LCP checks about once a day, asks before installing, and never updates during a recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { updates.updatesTabAppeared() }
    }
}

/// Terms, Canvas refresh, the Lecture feed and transcript sections.
private struct ClassesSettingsTab: View {
    @ObservedObject var model: WorkspaceModel
    @State private var showsRefine = false

    var body: some View {
        Form {
            Section(SettingsSection.terms.title) {
                ForEach(model.state.terms) { term in
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(term.name).font(.headline)
                            Text(term.timeZoneID).font(.caption).foregroundStyle(.secondary)
                            if let starts = term.startDate, let ends = term.endDate { Text("\(starts.label) – \(ends.label)").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button("Edit…") { model.inWorkspace("Edit Term") { model.editingTermID = term.id; model.presentedEditor = .editTerm } }
                            .accessibilityLabel("Edit academic term \(term.name)")
                        Toggle("Archived", isOn: Binding(get: { term.archived }, set: { value in model.mutate { state in if let i = state.terms.firstIndex(where: { $0.id == term.id }) { state.terms[i].archived = value } } })).toggleStyle(.checkbox)
                            .accessibilityLabel("Archive academic term \(term.name)")
                    }.padding(.vertical, 5)
                }
                Button("Create a Term…") { model.inWorkspace("Create a Term") { model.presentedEditor = .newTerm } }
                Text("Archived terms are hidden from the sidebar until Show Archived is on; their context stays available.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(SettingsSection.canvasRefresh.title) {
                Picker("Refresh interval", selection: Binding(get: { model.canvasSyncInterval }, set: model.setCanvasSyncInterval)) {
                    ForEach(CanvasSyncInterval.allCases) { interval in
                        Text(interval.label).tag(interval)
                    }
                }
                LabeledContent("Status") { Text(model.canvasSyncStatus).multilineTextAlignment(.trailing) }
                if let lastRun = model.canvasSyncLastRun {
                    LabeledContent("Last successful refresh", value: lastRun.formatted(date: .abbreviated, time: .shortened))
                } else {
                    LabeledContent("Last successful refresh", value: "Not yet")
                }
                LabeledContent("Pending reviews", value: String(model.canvasSyncPendingReviews.count))
                HStack {
                    Button("Refresh Canvas Now", systemImage: "arrow.clockwise") { model.syncCanvasNow() }
                        .disabled(model.canvasSyncInProgress)
                    Button("Review Next Item") { model.presentNextCanvasReview() }
                        .disabled(model.canvasSyncPendingReviews.isEmpty)
                }
                Text("LCP brings in Canvas updates for classes you subscribe, and new deadlines wait for your review.")
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("How it works") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Each class subscribes to one Canvas course, chosen in that class's University Services view. LCP imports read-only snapshots of assignments, quizzes, announcements and calendar events for subscribed classes only.")
                        Text("New or changed official deadlines go to the review queue. They never overwrite your progress, submission links, citations or reviewed coursework until you approve the saved Canvas source.")
                        Text("Connect UCI Canvas in Connections, open a class, choose University Services → UCI Canvas, load your courses and select one. Automatically import new Canvas updates is on by default and can pause future imports for that class. Classes without a subscription, and archived classes, are skipped.")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            Section(SettingsSection.lectureFeed.title) {
                LabeledContent("Local Folder") { Text(model.rootURL.appendingPathComponent("Feed").path).font(.caption).textSelection(.enabled) }
                if let feed = model.state.feedGeneration {
                    LabeledContent("Producer", value: feed.producer)
                    LabeledContent("Environment", value: feed.environment)
                    LabeledContent("Exported", value: feed.exportedAt.formatted())
                    LabeledContent("Imported", value: feed.importedAt.formatted())
                } else { Text("No generation imported. Set up the receive-only feed separately, or choose a feed folder from a class's Lectures tab.").foregroundStyle(.secondary) }
                HStack {
                    Button("Import Latest Synced Feed") { model.inWorkspace("Import Latest Synced Feed") { model.importFeed(from: model.rootURL.appendingPathComponent("Feed", isDirectory: true)) } }
                    Button("Clear Unpinned Transcript Cache…", role: .destructive) { model.confirmUnpinnedCacheCleanup() }
                }
                Text("A read-only, one-way snapshot: an incomplete generation never replaces the last verified one. Record from a class's Lectures tab or the toolbar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(SettingsSection.transcriptSections.title) {
                let count = model.refinableTranscripts.count
                LabeledContent("Can be refined", value: TranscriptRefineSheet.qualifyText(total: count, reRefine: model.reRefinableTranscriptCount))
                Button("Refine Transcript Sections…") { showsRefine = true }
                    .disabled(count == 0)
                Text("Transcripts saved as one long passage can be split into sentence sections with approximate times, using the recordings on this Mac. Nothing is sent anywhere.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsRefine) { TranscriptRefineSheet(model: model, scope: .all) { showsRefine = false } }
    }
}

/// LCP Sync and Transcription. Each keeps its own complete form (with its sheets and
/// dialogs); a switch at the top chooses which one shows.
private struct AccountsSettingsTab: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Account", selection: $model.accountsPart) {
                    Text(SettingsSection.lcpSync.title).tag(SettingsSection.lcpSync)
                    Text(SettingsSection.transcription.title).tag(SettingsSection.transcription)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                Button("University Accounts in Connections…") { model.openUniversityAccounts() }
                    .buttonStyle(.link)
                    .foregroundStyle(WorkspacePalette.accent)
                    .help("Canvas and Google accounts are on the Connections page.")
            }
            .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 2)
            // `.id` stays on content inside a plain container (see below).
            if model.accountsPart == .transcription {
                ElevenLabsSettingsView(credentials: .forLibrary(model.rootURL)).id(model.rootURL)
            } else if let sync = model.sync {
                SyncSettingsView(sync: sync).id(model.rootURL)
            } else {
                Form { Text("Open a library to use LCP Sync.").foregroundStyle(.secondary) }.formStyle(.grouped)
            }
        }
    }
}

// The toolbar-style Settings TabView labels every tab whose root view carries
// the same explicit identity with the first such tab's label, so these tabs keep
// `.id(model.rootURL)` on their content inside a plain container, never on the
// view that receives `.tabItem`.
private struct AgentAccessSettingsTab: View {
    @ObservedObject var model: WorkspaceModel
    var body: some View {
        VStack(spacing: 0) {
            if let sync = model.sync {
                AgentAccessSettingsView(agent: sync.agentAccess, sync: sync, classes: model.activeClasses,
                                        openLocalAgents: { model.openLocalAgentConnections() },
                                        openSyncSignIn: { model.openSettings(.lcpSync) }).id(model.rootURL)
            } else {
                Form { Text("Open a library to share classes with an agent.").foregroundStyle(.secondary) }.formStyle(.grouped)
            }
        }
    }
}
