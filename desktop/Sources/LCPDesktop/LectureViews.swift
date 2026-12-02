import SwiftUI
import AppKit
import LCPContextCore
import LCPContextServices

struct LectureLibraryView: View {
    @ObservedObject var model: WorkspaceModel
    let classID: UUID
    @Binding var selectedRecordingID: UUID?
    @Binding var showUnassigned: Bool
    @State private var removing: UUID?
    var recordings: [LectureRecording] { model.classLectures(classID: classID, includingUnassigned: showUnassigned) }
    var body: some View {
        let missing = model.lecturesMissingTranscripts(classID: classID)
        VStack(alignment: .leading, spacing: 12) {
            PendingCaptureBanner(model: model)
            // Record for this class (formerly the class Capture tab).
            if let enrollment = model.state.classes.first(where: { $0.id == classID }) {
                ClassRecordBar(model: model, enrollment: enrollment)
            }
            HStack(spacing: 12) {
                if let feedLine = model.lectureFeedLine {
                    Text(feedLine).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !missing.isEmpty {
                    Button("Transcribe Missing…", systemImage: "waveform.and.mic") { model.transcribeMissingClassID = classID }
                        .help("Transcribe \(missing.count) lecture\(missing.count == 1 ? "" : "s") that have audio and no transcript")
                }
                Toggle("Unassigned", isOn: $showUnassigned).toggleStyle(.checkbox)
                Menu("Import Feed") {
                    Button("Import Latest Synced Generation") { importFeed(model.rootURL.appendingPathComponent("Feed", isDirectory: true)) }
                    Button("Choose Feed Folder…") { chooseFeed() }
                }
                .fixedSize()
            }
            if recordings.isEmpty {
                ContentUnavailableView("No Lectures Yet", systemImage: "waveform", description: Text("Choose Record to record a lecture. Recordings and their transcripts appear here."))
            } else {
                recordingPanes
            }
        }
        .onChange(of: recordings.map(\.id)) { _, visibleIDs in
            if let selectedRecordingID, !visibleIDs.contains(selectedRecordingID) { self.selectedRecordingID = nil }
        }
        .task(id: recordings.map(\.id)) { await model.loadLectureDurations(recordings) }
        .onAppear {
            if let id = model.previewRemoveRecordingID { selectedRecordingID = id; removing = id }
            else if let id = model.previewSelectedRecordingID { selectedRecordingID = id }
        }
        .modifier(RemoveRecordingConfirmation(model: model, recordingID: $removing))
    }

    private var recordingPanes: some View {
        HSplitView {
            List(recordings, selection: $selectedRecordingID) { recording in
                let row = model.lectureRow(recording)
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(row.title).font(.headline).lineLimit(1)
                        if recording.classID == nil {
                            Text("Unassigned · review class association").font(.caption).foregroundStyle(.orange)
                        }
                        if !row.details.isEmpty {
                            Text(row.details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    MoreActionsMenu(title: "Actions for \(row.title)") {
                        LectureActions(model: model, recording: recording, remove: { removing = recording.id })
                    }
                }
                .padding(.vertical, 6)
                .help(row.tooltip)
                .accessibilityElement(children: .combine)
                .tag(recording.id)
                .contextMenu { LectureActions(model: model, recording: recording, remove: { removing = recording.id }) }
            }
            .scrollContentBackground(.hidden)
            .frame(minWidth: 210, idealWidth: 280, maxWidth: 380, minHeight: 0, maxHeight: .infinity)
            .workspacePanel()
            VStack {
                if let selected = recordings.first(where: { $0.id == selectedRecordingID }) {
                    LectureDetailView(model: model, recording: selected, viewingClassID: classID,
                                      elevenLabs: .forLibrary(model.rootURL), remove: { removing = selected.id }).id(selected.id)
                } else { ContentUnavailableView("Choose a Lecture", systemImage: "text.page") }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        }
    }
    private func chooseFeed() {
        let panel = NSOpenPanel(); panel.title = "Choose Desktop Snapshot Feed"; panel.canChooseDirectories = true; panel.canChooseFiles = false
        guard panel.runModal() == .OK, let url = panel.url else { return }; importFeed(url)
    }
    private func importFeed(_ url: URL) {
        model.importFeed(from: url)
    }
}

/// A lecture's ⋯ and context menu actions.
private struct LectureActions: View {
    @ObservedObject var model: WorkspaceModel
    let recording: LectureRecording
    let remove: () -> Void

    var body: some View {
        Button("Copy Filename") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(recording.filename, forType: .string)
        }
        Button("Refine Transcript Sections…") { model.transcriptRefineScope = .lecture(recording.id) }
            .disabled(!model.canRefineSections(recording.id))
        Divider()
        switch model.recordingRemoval(recording.id) {
        case .allowed:
            Button("Remove Recording…", role: .destructive, action: remove)
        case .refused(let reason):
            Button("Remove Recording…", role: .destructive, action: remove).disabled(true)
            Text(reason)
        }
    }
}

/// "Remove Recording…": names the lecture and class, and says the files go to the Trash.
private struct RemoveRecordingConfirmation: ViewModifier {
    @ObservedObject var model: WorkspaceModel
    @Binding var recordingID: UUID?

    func body(content: Content) -> some View {
        let confirmation = recordingID.map(model.recordingRemovalConfirmation)
        content.confirmationDialog(confirmation?.title ?? "Remove Recording?",
                                   isPresented: Binding(get: { recordingID != nil }, set: { if !$0 { recordingID = nil } }),
                                   titleVisibility: .visible) {
            Button("Move to Trash and Remove", role: .destructive) {
                guard let id = recordingID else { return }
                recordingID = nil
                do { try model.removeRecording(id) } catch { model.errorMessage = "Nothing was removed. \(error.localizedDescription)" }
            }
            Button("Keep Recording", role: .cancel) { recordingID = nil }
        } message: {
            Text(confirmation?.message ?? "")
        }
    }
}

private struct LectureDetailView: View {
    @ObservedObject var model: WorkspaceModel
    let recording: LectureRecording
    let viewingClassID: UUID
    @ObservedObject var elevenLabs: ElevenLabsCredentials
    var remove: () -> Void = {}
    @StateObject private var playback = AudioPlaybackService()
    @State private var revisionID: UUID?
    @State private var audioLoadTask: Task<Void, Never>?
    @State private var showAssociationEditor = false
    @State private var showElevenLabs = false
    @State private var showTranscriptRecovery = false
    @State private var confirmNewTranscription = false
    var revisions: [TranscriptRevision] { model.state.transcriptRevisions.filter { $0.recordingID == recording.id }.sorted { $0.createdAt > $1.createdAt } }
    var revision: TranscriptRevision? {
        if let revisionID { return revisions.first { $0.id == revisionID } }
        guard let currentID = recording.currentTranscriptRevisionID else { return nil }
        return revisions.first { $0.id == currentID }
    }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                detailContents.padding(16).frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .task(id: recording.id) {
                // Synthetic previews only: show the transcript sections once they are laid out.
                guard model.previewScrollToTranscript else { return }
                for _ in 0..<4 {
                    try? await Task.sleep(for: .milliseconds(500))
                    proxy.scrollTo("lcp-transcript", anchor: .top)
                }
            }
        }
        .onDisappear {
            audioLoadTask?.cancel()
            audioLoadTask = nil
            playback.unload()
        }
        .sheet(isPresented: $showAssociationEditor) { RecordingClassAssociationEditor(model: model, recording: recording) }
        .sheet(isPresented: $showElevenLabs) { ElevenLabsConnectionSheet(credentials: elevenLabs) }
        .sheet(isPresented: $showTranscriptRecovery) {
            ElevenLabsTranscriptRecoveryView(recording: recording, hasKey: elevenLabs.status?.isConfigured == true) { source in
                model.transcribeLectureLocally(recording.id, source: source)
            }
        }
        .confirmationDialog("Submit this recording to ElevenLabs again?", isPresented: $confirmNewTranscription) {
            Button("Submit New Transcription") { model.transcribeLectureLocally(recording.id, source: .newSubmission) }
        } message: {
            Text("A previous response is saved on this Mac. A new submission may incur another transcription charge.")
        }
        .task(id: model.rootURL) { await elevenLabs.refreshStatus() }
    }

    private var detailContents: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(LectureRowPresentation.title(for: recording)).font(.title3.weight(.semibold)).textSelection(.enabled)
                    .help(recording.filename)
                Spacer()
                if recording.retired { Label("Retired at Server", systemImage: "archivebox").font(.caption).foregroundStyle(.secondary) }
                Menu {
                    Button("Copy Filename") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(recording.filename, forType: .string)
                    }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Lecture actions")
            }
            if let details = Optional(model.lectureRow(recording).details), !details.isEmpty {
                Text(details.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
            }
            if recording.classID == nil {
                HStack {
                    Text("Review this historical recording before class-scoped retrieval.").font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("Associate with This Class") {
                        model.mutate { state in
                            guard let index = state.recordings.firstIndex(where: { $0.id == recording.id }), state.recordings[index].classID == nil,
                                  state.classes.contains(where: { $0.id == viewingClassID }) else { throw DesktopUIError.message("This lecture's class association changed. Review its current association before assigning it.") }
                            state.recordings[index].classID = viewingClassID
                        }
                    }
                        .accessibilityLabel("Associate \(recording.filename) with \(model.state.classes.first { $0.id == viewingClassID }?.shortLabel ?? "the selected class")")
                }
            } else {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Academic Class").font(.caption).foregroundStyle(.secondary)
                        Text(lectureAcademicClassLabel(recording.classID, state: model.state)).font(.callout).textSelection(.enabled)
                    }
                    Spacer()
                    Button("Change Class…") { showAssociationEditor = true }
                        .accessibilityLabel("Review class association for \(recording.filename)")
                }
            }
            if let history = recording.associationHistory, !history.isEmpty {
                RecordingAssociationHistoryView(model: model, history: history)
            }
            if let capturedAt = recording.capturedAt {
                Text(["Captured \(capturedAt.formatted())", recording.timeZoneID].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            } else if recording.legacyLocalTimestamp != nil {
                Text("Time taken from the filename").font(.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup("Recording Facts") {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                    fact("Filename", recording.filename)
                    fact("Finalized locally", recording.status.finalizedLocally)
                    fact("Server received", recording.status.serverReceived)
                    fact("Processing", recording.status.processing)
                    fact("Quality", recording.status.quality)
                    fact("Transcript content", recording.status.transcriptAvailable)
                    fact("Drive publication", recording.status.drivePublication)
                    fact("External agent ingestion", recording.status.externalIngestion)
                }.font(.caption).padding(.vertical, 8)
            }
            Divider()
            audioControls
            transcriptionControls
            removeControls
            if !revisions.isEmpty {
                Picker("Transcript Revision", selection: $revisionID) {
                    Text(recording.currentTranscriptRevisionID == nil ? "No current accepted content" : "Current accepted revision").tag(nil as UUID?)
                    ForEach(revisions.filter { $0.id != recording.currentTranscriptRevisionID }) { r in
                        Text("Historical · \(r.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(String(r.content.sha256.prefix(10)))").tag(Optional(r.id))
                    }
                }
                if revisionID != nil { Text("Viewing an explicitly selected historical revision. Current processing facts may differ.").font(.caption).foregroundStyle(.orange) }
            }
            if let revision {
                Color.clear.frame(height: 0).id("lcp-transcript")
                if let coverage = LectureCoverage.text(for: revision) {
                    Label(coverage, systemImage: "scissors")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if revision.volumeNormalized == true {
                    Label("The recording was quiet, so its volume was raised for transcription. The original audio is unchanged.",
                          systemImage: "speaker.wave.2")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let note = TranscriptTimingNote.text(for: revision) {
                    Label(note, systemImage: revision.timingSource == "approximate" ? "clock.badge.questionmark" : "text.alignleft")
                        .font(.callout).foregroundStyle(.secondary)
                        .help(revision.timingSource == "approximate"
                              ? "LCP estimated these times on this Mac from where the recording has speech. They can be off by several seconds."
                              : "Use Refine Transcript Sections… in the ⋯ menu to split it into sentence sections.")
                }
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(Array(revision.cues.enumerated()), id: \.offset) { index, cue in
                        HStack(alignment: .top, spacing: 12) {
                            if revision.usesRecordingTiming != true {
                                VStack(alignment: .leading, spacing: 5) {
                                    Button(formatDuration(cue.start)) { play(from: cue.start) }
                                        .buttonStyle(.link).disabled(playback.recordingID != recording.id)
                                        .font(.system(.callout, design: .monospaced))
                                        .accessibilityLabel("Play \(recording.filename) at \(formatDuration(cue.start))")
                                    if let speaker = cue.speaker { Text(speaker).font(.caption2).foregroundStyle(.secondary) }
                                }.frame(width: 70, alignment: .leading)
                            }
                            Text(cue.text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            MoreActionsMenu(title: "Citation actions for \(recording.filename), \(RetrievalService.timingLabel(cue, in: revision))") {
                                Button("Open Exact Citation") { model.presentedCitation = citation(revision, cueIndex: index) }
                                Button("Copy Citation Link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(CitationLink.url(for: citation(revision, cueIndex: index)).absoluteString, forType: .string) }
                                Button("Bookmark Cue") { bookmark(revision, cueIndex: index) }
                            }
                            .disabled(recording.classID == nil)
                        }.padding(12).background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                    }
                    ForEach(Array(revision.audioEvents.enumerated()), id: \.offset) { _, event in
                        Text("[\(formatDuration(event.start))] \(event.text)").font(.caption).italic().foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 8)
            } else {
                ContentUnavailableView("Transcript Content Unavailable", systemImage: "text.badge.xmark", description: Text("No accepted transcript revision is cached. Status does not trigger transcription or a retry. You can continue using materials and notes."))
            }
        }
    }
    private var audioControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if playback.recordingID == recording.id {
                    Button(playback.isPlaying ? "Pause" : "Play") {
                        if playback.isPlaying { playback.pause() } else { play() }
                    }
                    .accessibilityLabel(playback.isPlaying ? "Pause \(recording.filename)" : "Play \(recording.filename)")
                    Text("\(formatDuration(playback.currentTime)) / \(formatDuration(playback.duration))")
                        .font(.caption.monospacedDigit())
                        .accessibilityLabel("\(formatDuration(playback.currentTime)) of \(formatDuration(playback.duration))")
                } else if let path = recording.localAudioPath, path.hasPrefix("/"), !path.utf8.contains(0) {
                    Button("Load Linked Audio") {
                        loadAudio(URL(fileURLWithPath: path, isDirectory: false), rememberLink: false)
                    }
                    .accessibilityHint("Verifies the saved audio file for \(recording.filename) and enables playback.")
                }
                Button(recording.localAudioPath == nil ? "Choose Local Audio…" : "Relink Audio…", action: chooseAudio)
                    .accessibilityHint("Choose an audio file matching this lecture’s size and SHA-256.")
                if audioLoadTask != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Verifying local audio")
                }
            }
            .disabled(audioLoadTask != nil)
            Text(playback.status).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var removeControls: some View {
        let removal = model.recordingRemoval(recording.id)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button("Remove Recording…", systemImage: "trash", role: .destructive, action: remove)
                .disabled(removal != .allowed)
            if case .refused(let reason) = removal {
                Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var transcriptionControls: some View {
        let pending = LocalLectureTranscription(library: model.rootURL, recording: recording).hasSavedResponse
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Label("Local transcription", systemImage: "waveform.and.mic")
                    .font(.headline)
                Spacer()
                if let status = model.transcriptionStatus(for: recording.id) {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
            // A recorder left running past the class: choose how much Transcribe Locally sends.
            VStack(alignment: .leading, spacing: 4) {
                if !pending, model.transcriptionPlans[recording.id] != nil {
                    if model.sendLimit(recording.id) != nil || model.longRecordingOffer(recording.id) != nil {
                        Text(model.sendPlanText(recording.id) ?? "").font(.callout).foregroundStyle(.secondary)
                    }
                    SendLimitPicker(model: model, recordingID: recording.id, disabled: model.isTranscribing(recording.id))
                }
            }
            .task(id: recording.id) {
                if recording.currentTranscriptRevisionID == nil, recording.localAudioPath != nil {
                    await model.measureTranscriptionPlan(recording)
                }
            }
            HStack(spacing: 10) {
                if model.isTranscribing(recording.id) {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { model.cancelLocalTranscription(recording.id) }
                } else if pending {
                    Button("Recover Saved Response") { model.transcribeLectureLocally(recording.id) }
                    if elevenLabs.status?.isConfigured == true {
                        Button("New Transcription…") { confirmNewTranscription = true }
                    }
                } else if elevenLabs.status?.isConfigured == true {
                    Button(recording.currentTranscriptRevisionID == nil ? "Transcribe Locally" : "Transcribe Again Locally",
                           systemImage: "waveform.and.mic") {
                        model.transcribeLectureLocally(recording.id)
                    }
                    .buttonStyle(.bordered)
                    .disabled(recording.localAudioPath == nil || model.transcriptionStatus(for: recording.id) == "Transcript saved locally.")
                    if elevenLabs.status == .checkFailed {
                        Button("Manage ElevenLabs…") { showElevenLabs = true }
                    }
                } else if elevenLabs.status == nil {
                    ProgressView("Reading connection…").controlSize(.small)
                } else {
                    Button("Set Up ElevenLabs…", systemImage: "key") { showElevenLabs = true }
                }
            }
            if !model.isTranscribing(recording.id), recording.localAudioPath != nil {
                Button("Recover Existing Transcript…") { showTranscriptRecovery = true }
            }
            Text(pending ? "The previous response is available on this Mac for recovery." : "Transcribe Locally sends this audio to ElevenLabs. You can also recover a previous result using its transcription ID or JSON export.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }
    /// A known fact; unknown values are left out.
    @ViewBuilder private func fact(_ label: String, _ value: String) -> some View {
        if !value.isEmpty, value != "unknown" {
            GridRow { Text(label).foregroundStyle(.secondary); Text(value.replacingOccurrences(of: "_", with: " ")).textSelection(.enabled) }
        }
    }
    private func citation(_ revision: TranscriptRevision, cueIndex: Int) -> SourceCitation {
        SourceCitation(classID: recording.classID ?? viewingClassID, sourceKind: "transcript", sourceID: recording.id, revisionID: revision.id, payloadSHA256: revision.content.sha256, locator: .cues(start: cueIndex, end: cueIndex), label: "\(recording.filename) [\(RetrievalService.timingLabel(revision.cues[cueIndex], in: revision))]")
    }
    private func bookmark(_ revision: TranscriptRevision, cueIndex: Int) {
        guard let repository = model.repository, let classID = recording.classID else { return }
        model.perform {
            let source = try RetrievalService(repository: repository).pin(citation(revision, cueIndex: cueIndex))
            try repository.update { $0.activities.append(ActivityEntry(classID: classID, kind: "bookmark", title: source.label, body: revision.cues[cueIndex].text, citations: [source])) }
            model.notice = "Bookmarked the exact cue and retained its revision."
        }
    }
    private func chooseAudio() {
        let panel = NSOpenPanel()
        panel.title = "Choose Audio for This Lecture"
        panel.message = "LCP verifies the file’s size and SHA-256 before linking it to this lecture."
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadAudio(url, rememberLink: true)
    }
    private func loadAudio(_ url: URL, rememberLink: Bool) {
        guard audioLoadTask == nil else { return }
        audioLoadTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { audioLoadTask = nil } }
            do {
                try await playback.load(url: url, recording: recording)
                guard !Task.isCancelled, rememberLink else { return }
                model.mutate { state in
                    guard let i = state.recordings.firstIndex(where: { $0.id == recording.id }),
                          state.recordings[i].sizeBytes == recording.sizeBytes,
                          state.recordings[i].sha256 == recording.sha256,
                          state.recordings[i].localAudioPath == recording.localAudioPath else {
                        throw DesktopUIError.message("This lecture changed during verification. Reopen it to link its audio.")
                    }
                    state.recordings[i].localAudioPath = url.path
                }
            } catch {
                if !Task.isCancelled { model.errorMessage = error.localizedDescription }
            }
        }
    }
    private func play(from time: TimeInterval? = nil) {
        do { try playback.play(from: time) }
        catch { model.errorMessage = error.localizedDescription }
    }
}


private struct RecordingClassAssociationEditor: View {
    @ObservedObject var model: WorkspaceModel
    let recording: LectureRecording
    @Environment(\.dismiss) private var dismiss
    @State private var previousClassID: UUID?
    @State private var previousAssociationHistory: [RecordingAssociationRevision]?
    @State private var selectedClassID: UUID?
    @State private var reviewedClassID: UUID?
    @State private var confirmChange = false

    init(model: WorkspaceModel, recording: LectureRecording) {
        self.model = model
        self.recording = recording
        _previousClassID = State(initialValue: recording.classID)
        _previousAssociationHistory = State(initialValue: recording.associationHistory)
        _selectedClassID = State(initialValue: recording.classID)
    }
    private var sourceAssociationIsCurrent: Bool {
        guard let current = model.state.recordings.first(where: { $0.id == recording.id }) else { return false }
        return current.classID == previousClassID && current.associationHistory == previousAssociationHistory
    }
    private var selectionIsValid: Bool {
        selectedClassID == nil || model.state.classes.contains { $0.id == selectedClassID }
    }
    private var classes: [ClassEnrollment] {
        model.state.classes.sorted {
            lectureAcademicClassLabel($0.id, state: model.state).localizedStandardCompare(lectureAcademicClassLabel($1.id, state: model.state)) == .orderedAscending
        }
    }
    var body: some View {
        EditorFrame(title: "Review Lecture Class Association", canSave: sourceAssociationIsCurrent && selectionIsValid && selectedClassID != previousClassID,
                    saveLabel: "Review Change…", save: reviewChange) {
            VStack(alignment: .leading, spacing: 18) {
                Text(recording.filename).font(.headline).textSelection(.enabled)
                LabeledContent("Current Academic Class") {
                    Text(lectureAcademicClassLabel(previousClassID, state: model.state)).multilineTextAlignment(.trailing)
                }
                Picker("New Academic Class", selection: $selectedClassID) {
                    Text("Unassigned").tag(nil as UUID?)
                    ForEach(classes) { enrollment in
                        Text(lectureAcademicClassLabel(enrollment.id, state: model.state)).tag(Optional(enrollment.id))
                    }
                }
                .accessibilityHint("Choose a term-specific class or Unassigned. The choice is saved only after the following confirmation.")
                Text("Future lecture browsing and search use the new academic class. Existing saved citations stay linked to their original class and exact transcript revision.")
                    .foregroundStyle(.secondary)
                Text("This correction changes which class lists the lecture. Its audio file, recording destination, and Drive publication history are preserved.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Every saved association change is retained in the lecture's history.").font(.caption).foregroundStyle(.secondary)
                if !selectionIsValid { Text("The selected class is no longer available. Choose an existing class or Unassigned.").font(.caption).foregroundStyle(.orange) }
                if !sourceAssociationIsCurrent { Text("This lecture's association history changed while the review was open. Cancel and reopen the review before saving.").font(.caption).foregroundStyle(.orange) }
                Spacer(minLength: 0)
            }.padding(.bottom, 16)
        }
        .confirmationDialog("Save this lecture's class association change?", isPresented: $confirmChange, titleVisibility: .visible) {
            Button("Save Class Change", action: applyReviewedChange)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("From: \(lectureAcademicClassLabel(previousClassID, state: model.state))\nTo: \(lectureAcademicClassLabel(reviewedClassID, state: model.state))\n\nSaved citations retain their original class and source revision. Recording and publication identities stay unchanged.")
        }
    }
    private func reviewChange() {
        model.refresh()
        guard sourceAssociationIsCurrent else {
            model.errorMessage = "This lecture's class association or history changed while you were reviewing it. Cancel and reopen the review before saving."
            return
        }
        guard selectionIsValid, selectedClassID != previousClassID else { return }
        reviewedClassID = selectedClassID
        confirmChange = true
    }
    private func applyReviewedChange() {
        guard reviewedClassID != previousClassID else { return }
        model.mutate { state in
            guard let index = state.recordings.firstIndex(where: { $0.id == recording.id }) else {
                throw DesktopUIError.message("The lecture is unavailable. Its existing context has not been changed.")
            }
            guard state.recordings[index].classID == previousClassID,
                  state.recordings[index].associationHistory == previousAssociationHistory else {
                throw DesktopUIError.message("This lecture's class association or history changed while you were reviewing it. Cancel and reopen the review before saving.")
            }
            guard reviewedClassID == nil || state.classes.contains(where: { $0.id == reviewedClassID }) else {
                throw DesktopUIError.message("The reviewed target class is unavailable. Choose an existing class or Unassigned.")
            }
            state.recordings[index].classID = reviewedClassID
        }
        if model.errorMessage == nil {
            model.notice = "Lecture association updated. Future browsing uses \(lectureAcademicClassLabel(reviewedClassID, state: model.state)); saved citations retain their original class and transcript revision."
            dismiss()
        }
    }
}

private struct RecordingAssociationHistoryView: View {
    @ObservedObject var model: WorkspaceModel
    let history: [RecordingAssociationRevision]
    var body: some View {
        DisclosureGroup("Class Association History · \(history.count) change(s)") {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(history.sorted { $0.changedAt == $1.changedAt ? $0.id.uuidString < $1.id.uuidString : $0.changedAt > $1.changedAt }) { revision in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(revision.changedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            Text("From: \(lectureAcademicClassLabel(revision.fromClassID, state: model.state))").font(.callout)
                            Text("To: \(lectureAcademicClassLabel(revision.toClassID, state: model.state))").font(.callout)
                            if !revision.retainedCitations.isEmpty {
                                Text("\(revision.retainedCitations.count) existing exact citation(s) retained with their original class and revision.").font(.caption).foregroundStyle(.secondary)
                                FlowCitationLinks(citations: revision.retainedCitations, open: { model.presentedCitation = $0 })
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(.vertical, 8)
            }.frame(height: CGFloat(min(history.count, 2)) * 90)
            Text("Association history is retained automatically. Correcting a class association does not rewrite an earlier saved citation.").font(.caption2).foregroundStyle(.secondary)
        }
    }
}

private func lectureAcademicClassLabel(_ id: UUID?, state: ContextState) -> String {
    guard let id else { return "Unassigned" }
    guard let enrollment = state.classes.first(where: { $0.id == id }) else { return "Unavailable academic class" }
    let term = state.terms.first(where: { $0.id == enrollment.termID })?.name
    return [enrollment.displayLabel, term, enrollment.section.isEmpty ? nil : "Section " + enrollment.section]
        .compactMap { $0 }.joined(separator: " · ")
}
