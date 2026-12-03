import SwiftUI
import AVFoundation
import LCPClient
import LCPContextCore
import LCPContextServices

/// The colors of recording controls: every Record and Start Recording is red; the level meter is LCP's accent.
enum RecordingColors {
    static let startRecording = Color.red
    static let levelMeter = WorkspacePalette.accent
    /// Checkboxes in LCP's own sheets (Transcribe Missing) use LCP's accent.
    static let checkbox = WorkspacePalette.accent
}

/// What a transcript says about the part of its recording that was sent.
enum LectureCoverage {
    static func text(for revision: TranscriptRevision) -> String? {
        guard let covered = revision.coveredDuration else { return nil }
        let rest = revision.coverageReason == TranscriptCoverageReason.sendLimit.rawValue ? "was not sent" : "was silent"
        return "Transcribed the first \(LectureRowPresentation.durationText(covered)); the rest \(rest)."
    }
}

// MARK: Long recordings with no clear end

/// A recording that would send far more than its class (a recorder left running into the next
/// class, whether or not its sound seems to end). LCP offers to send only the start.
struct LongRecordingOffer: Equatable {
    /// Without a parseable schedule, recordings longer than this are offered a limit.
    static let unscheduledThreshold: TimeInterval = 3 * 3_600
    /// After the scheduled length, keep this much in case class ran over.
    static let classEndMargin: TimeInterval = 10 * 60
    static let defaultManualMinutes = 90

    let duration: TimeInterval
    /// What would be sent without a limit (after any trailing-silence trim).
    let sendDuration: TimeInterval
    /// The scheduled session length plus the margin, from the recording's start; nil without a schedule.
    let classEnd: TimeInterval?
}

enum SendLimitChoice: Equatable, Hashable {
    case classEnd
    case firstMinutes(Int)
    case all
}

// MARK: Rows

/// What a lecture row shows: a human name, then only what is known (never "unknown").
struct LectureRowPresentation: Equatable {
    let title: String
    let details: [String]
    let tooltip: String

    /// "Thu, Nov 19 · 3:39 PM" from the capture time, else the legacy or filename time, else the filename.
    static func title(for recording: LectureRecording) -> String {
        if let capturedAt = recording.capturedAt {
            let zone = recording.timeZoneID.flatMap(TimeZone.init(identifier:)) ?? .current
            return format(capturedAt, in: zone)
        }
        // Legacy times are wall-clock times with no known zone: show them as written.
        for text in [recording.legacyLocalTimestamp, recording.filename].compactMap({ $0 }) {
            if let date = wallClockTime(in: text) { return format(date, in: TimeZone(identifier: "UTC")!) }
        }
        return (recording.filename as NSString).deletingPathExtension
    }

    /// "1 h 10 min", "5 min", "Under 1 min".
    static func durationText(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded(.down))
        if minutes < 1 { return "Under 1 min" }
        let hours = minutes / 60, rest = minutes % 60
        if hours == 0 { return "\(minutes) min" }
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }

    private static func format(_ date: Date, in zone: TimeZone) -> String {
        let day = DateFormatter(), time = DateFormatter()
        for formatter in [day, time] { formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = zone }
        day.dateFormat = "EEE, MMM d"
        time.dateFormat = "h:mm a"
        return "\(day.string(from: date)) · \(time.string(from: date))"
    }

    private static func wallClockTime(in text: String) -> Date? {
        let pattern = try? NSRegularExpression(pattern: #"(\d{4})-(\d{2})-(\d{2})_(\d{2})(\d{2})"#)
        guard let match = pattern?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let parts = (1...5).compactMap { Range(match.range(at: $0), in: text).flatMap { Int(text[$0]) } }
        guard parts.count == 5 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4]))
    }
}

extension LectureRecording {
    /// Removed with Remove Recording: its audio went to the Trash. The library keeps the
    /// record's identity (recordings are retired, never dropped), hidden everywhere.
    var isRemovedByUser: Bool { retired && status.processing == "removed_by_user" }
}

enum RecordingRemoval: Equatable {
    case allowed
    case refused(String)
}

enum AutoTranscribeAvailability: Equatable {
    case available
    case disabled(String)
    case ignored(String)
}

extension WorkspaceModel {
    func lectureRow(_ recording: LectureRecording) -> LectureRowPresentation {
        var details: [String] = []
        if let duration = lectureDuration(recording) { details.append(LectureRowPresentation.durationText(duration)) }
        if let status = transcriptStatusText(recording) { details.append(status) }
        return LectureRowPresentation(title: LectureRowPresentation.title(for: recording), details: details, tooltip: recording.filename)
    }

    func lectureDuration(_ recording: LectureRecording) -> TimeInterval? {
        if let known = lectureDurations[recording.id] { return known }
        let transcript = state.transcriptRevisions.first { $0.id == recording.currentTranscriptRevisionID }
        return transcript.map(\.duration).flatMap { $0 > 0 ? $0 : nil }
    }

    /// Plain words, or nil when nothing is known.
    func transcriptStatusText(_ recording: LectureRecording) -> String? {
        if isTranscribing(recording.id) { return "Transcribing…" }
        if transcriptionFailures.contains(recording.id) { return "Transcription failed" }
        if recording.currentTranscriptRevisionID != nil || ["available", "yes"].contains(recording.status.transcriptAvailable) {
            return "Transcript ready"
        }
        if recording.localAudioPath != nil || recording.status.transcriptAvailable == "no" { return "No transcript" }
        return nil
    }

    /// Lecture lengths for rows, read from local audio when no transcript says.
    func loadLectureDurations(_ recordings: [LectureRecording]) async {
        for recording in recordings where lectureDuration(recording) == nil {
            guard let path = recording.localAudioPath, path.hasPrefix("/"), FileManager.default.fileExists(atPath: path),
                  let seconds = try? await AVURLAsset(url: URL(fileURLWithPath: path)).load(.duration).seconds,
                  seconds.isFinite, seconds > 0 else { continue }
            lectureDurations[recording.id] = seconds
        }
    }

    func markTranscriptionStarted(_ recordingID: UUID) {
        transcribingIDs.insert(recordingID)
        transcriptionFailures.remove(recordingID)
    }

    func markTranscriptionFinished(_ recordingID: UUID, failed: Bool) {
        transcribingIDs.remove(recordingID)
        if failed { transcriptionFailures.insert(recordingID) } else { transcriptionFailures.remove(recordingID) }
    }

    /// One muted line, only while lectures from an imported feed are in the library.
    var lectureFeedLine: String? {
        guard let generation = state.feedGeneration,
              state.recordings.contains(where: { !$0.retired && $0.localAudioPath == nil }) else { return nil }
        return "Feed imported \(generation.importedAt.formatted(date: .abbreviated, time: .shortened))"
    }

    /// Newest first: capture time, else the name's time, else the filename.
    func sortedLectures(_ recordings: [LectureRecording]) -> [LectureRecording] {
        recordings.sorted { lhs, rhs in
            let left = lhs.capturedAt, right = rhs.capturedAt
            if let left, let right, left != right { return left > right }
            if (left == nil) != (right == nil) { return left != nil }
            return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedDescending
        }
    }

    // MARK: Capture ownership

    /// A recording still being recorded, or stopped and waiting for save or discard.
    func captureOwns(_ recordingID: UUID) -> Bool {
        previewCaptureOwnerIDs.contains(recordingID) || capture?.activeSession?.id == recordingID
            || capture?.pendingDecision?.id == recordingID
    }

    // MARK: Long recordings

    /// The class's scheduled session length plus the margin, when its meeting time parses.
    func classEndTime(_ recordingID: UUID) -> TimeInterval? {
        guard let recording = state.recordings.first(where: { $0.id == recordingID }) else { return nil }
        return state.classes.first { $0.id == recording.classID }
            .flatMap { ClassSessionSchedule.sessionLength(in: $0.sessionDetails) }
            .map { $0 + LongRecordingOffer.classEndMargin }
    }

    /// Offered by default when the part that would be sent (after any trailing-silence trim) is
    /// longer than twice the class session, or than 3 hours without a schedule. Whether the
    /// detector found an end of sound doesn't matter: a recorder left running into another
    /// class often has sound right to the end.
    func longRecordingOffer(_ recordingID: UUID) -> LongRecordingOffer? {
        guard let plan = transcriptionPlans[recordingID], state.recordings.contains(where: { $0.id == recordingID }) else { return nil }
        let classEnd = classEndTime(recordingID)
        let threshold = classEnd.map { 2 * ($0 - LongRecordingOffer.classEndMargin) } ?? LongRecordingOffer.unscheduledThreshold
        guard plan.sendDuration > threshold else { return nil }
        return LongRecordingOffer(duration: plan.duration, sendDuration: plan.sendDuration, classEnd: classEnd)
    }

    func sendChoice(_ recordingID: UUID) -> SendLimitChoice {
        if let chosen = sendChoices[recordingID] { return chosen }
        if longRecordingOffer(recordingID) == nil { return .all }
        return classEndTime(recordingID) != nil ? .classEnd : .firstMinutes(LongRecordingOffer.defaultManualMinutes)
    }

    /// Any lecture can be capped by hand; long recordings get a cap by default.
    func setSendChoice(_ choice: SendLimitChoice, for recordingID: UUID) {
        if case .classEnd = choice, classEndTime(recordingID) == nil { return }
        sendChoices[recordingID] = choice
    }

    /// Seconds to send from the start, or nil to send what trimming leaves.
    func sendLimit(_ recordingID: UUID) -> TimeInterval? {
        let available = transcriptionPlans[recordingID]?.sendDuration
        let limit: TimeInterval?
        switch sendChoice(recordingID) {
        case .classEnd: limit = classEndTime(recordingID)
        case .firstMinutes(let minutes): limit = Double(max(1, minutes)) * 60
        case .all: limit = nil
        }
        guard let limit else { return nil }
        // A limit at or past the end of what would be sent cuts nothing.
        if let available, limit >= available - 1 { return nil }
        return limit
    }

    func plannedSendDuration(_ recordingID: UUID) -> TimeInterval? {
        guard let plan = transcriptionPlans[recordingID] else { return nil }
        return sendLimit(recordingID).map { min($0, plan.sendDuration) } ?? plan.sendDuration
    }

    /// The row's "how much is sent" line.
    func sendPlanText(_ recordingID: UUID) -> String? {
        guard let plan = transcriptionPlans[recordingID] else { return nil }
        let length = "\(LectureRowPresentation.durationText(plan.duration)) long"
        if let limit = sendLimit(recordingID) {
            let part = LectureRowPresentation.durationText(limit)
            return sendChoice(recordingID) == .classEnd
                ? "\(length) · sends up to the class's end time: the first \(part)"
                : "\(length) · sends the first \(part)"
        }
        if let end = plan.trimEnd { return "\(length) · sends the first \(LectureRowPresentation.durationText(end))" }
        return "\(length) · sends all of it"
    }

    // MARK: Remove Recording

    private var recordingsFolderPath: String {
        rootURL.appendingPathComponent("Recordings", isDirectory: true).standardizedFileURL.path + "/"
    }

    /// LCP's synced-inbox / staging folder (~/Lectures/Incoming), where older captures and the
    /// retired feed kept their audio.
    private var inboxFolderPath: String {
        captureConfiguration.stagingDirectory.standardizedFileURL.path + "/"
    }

    private func isInInbox(_ recording: LectureRecording) -> Bool {
        recording.localAudioPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path.hasPrefix(inboxFolderPath) } ?? false
    }

    private var inboxDisplayPath: String {
        (captureConfiguration.stagingDirectory.standardizedFileURL.path as NSString).abbreviatingWithTildeInPath
    }

    func recordingRemoval(_ recordingID: UUID) -> RecordingRemoval {
        guard let recording = state.recordings.first(where: { $0.id == recordingID }) else {
            return .refused("This lecture is no longer in the library.")
        }
        if captureOwns(recordingID) {
            return .refused("This lecture is being recorded or is waiting for you to save or discard it.")
        }
        guard let path = recording.localAudioPath,
              URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(recordingsFolderPath) || isInInbox(recording) else {
            return .refused("Only a recording in this library's Recordings folder or the inbox folder (\(inboxDisplayPath)) can be removed here.")
        }
        if recording.currentTranscriptRevisionID != nil || state.transcriptRevisions.contains(where: { $0.recordingID == recordingID }) {
            return .refused("It has a transcript, so it stays in the library.")
        }
        if ContextRepository.allCitations(state).contains(where: { $0.sourceID == recordingID }) {
            return .refused("It is cited or pinned in notes, chats, coursework or proposals.")
        }
        if isTranscribing(recordingID) { return .refused("It is being transcribed.") }
        return .allowed
    }

    func recordingRemovalConfirmation(_ recordingID: UUID) -> (title: String, message: String) {
        guard let recording = state.recordings.first(where: { $0.id == recordingID }) else { return ("Remove Recording?", "") }
        let name = LectureRowPresentation.title(for: recording)
        let course = state.classes.first { $0.id == recording.classID }?.shortLabel ?? "this library"
        let location = isInInbox(recording)
            ? " in the old inbox folder \(inboxDisplayPath)"
            : ""
        let synced = isInInbox(recording)
            ? " If that folder is synced to other devices, the file leaves them too."
            : ""
        return ("Remove the \(name) recording from \(course)?",
                "The audio file (\(recording.filename))\(location) and its ready marker move to the macOS Trash, and the lecture leaves \(course). "
                + "Nothing is deleted: you can put the files back from the Trash in Finder.\(synced)")
    }

    /// Moves the audio and its ready marker to the Trash, then removes the lecture from the class
    /// in one edit (retired and hidden; the library never drops a recording's identity).
    /// If any step fails, the files are put back and nothing changes.
    func removeRecording(_ recordingID: UUID) throws {
        if case .refused(let reason) = recordingRemoval(recordingID) { throw DesktopUIError.message(reason) }
        guard let repository, let recording = state.recordings.first(where: { $0.id == recordingID }),
              let path = recording.localAudioPath else { throw DesktopUIError.message("This lecture is no longer in the library.") }
        let audio = URL(fileURLWithPath: path)
        let marker = audio.appendingPathExtension("ready.json")
        var moved: [(original: URL, trashed: URL)] = []
        do {
            moved.append((audio, try trashItem(audio)))
            if FileManager.default.fileExists(atPath: marker.path) { moved.append((marker, try trashItem(marker))) }
            try repository.update { state in
                guard let index = state.recordings.firstIndex(where: { $0.id == recordingID }), state.recordings[index] == recording else {
                    throw DesktopUIError.message("This lecture changed. Reopen it and try again.")
                }
                state.recordings[index].retired = true
                state.recordings[index].localAudioPath = nil
                state.recordings[index].status.processing = "removed_by_user"
                state.recordings[index].status.observedAt = Date()
            }
        } catch {
            for item in moved.reversed() { try? FileManager.default.moveItem(at: item.trashed, to: item.original) }
            throw error
        }
        lectureDurations[recordingID] = nil
        adoptRepositoryState()
        notice = "Moved to Trash: \(recording.filename)"
    }

    // MARK: Transcribe Missing

    /// The lectures a class lists: everything except recordings removed with Remove Recording.
    func classLectures(classID: UUID, includingUnassigned: Bool = false) -> [LectureRecording] {
        sortedLectures(state.recordings.filter {
            !$0.isRemovedByUser && ($0.classID == classID || (includingUnassigned && $0.classID == nil))
        })
    }

    /// The class's lectures with local audio and no transcript, newest first.
    func lecturesMissingTranscripts(classID: UUID) -> [LectureRecording] {
        let transcribed = Set(state.transcriptRevisions.map(\.recordingID))
        return sortedLectures(state.recordings.filter { recording in
            recording.classID == classID && !recording.retired && recording.currentTranscriptRevisionID == nil
                && !transcribed.contains(recording.id) && !["available", "yes"].contains(recording.status.transcriptAvailable) && !captureOwns(recording.id) && !isTranscribing(recording.id)
                && recording.localAudioPath.map { FileManager.default.fileExists(atPath: $0) } == true
        })
    }

    // MARK: Auto-transcribe

    func autoTranscribeAvailability(for pending: PendingCapture) -> AutoTranscribeAvailability {
        if let autoTranscribeOverride { return autoTranscribeOverride }
        guard elevenLabsConnected else { return .disabled("Connect ElevenLabs in Connections to transcribe automatically.") }
        if !CaptureConfirmationContent(pending: pending, classes: state.classes).warnings.isEmpty {
            return .ignored("This recording looks accidental, so it won't be transcribed automatically.")
        }
        return .available
    }

    func refreshElevenLabsConnection() async {
        if previewElevenLabsConnected { elevenLabsConnected = true; return }
        let credentials = ElevenLabsCredentials.forLibrary(rootURL)
        await credentials.refreshStatus()
        elevenLabsConnected = credentials.status?.isConfigured == true
    }

    /// After a successful save: transcribe in the background when turned on and not ignored.
    func autoTranscribeIfRequested(_ pending: PendingCapture) {
        guard autoTranscribeAfterSave, autoTranscribeAvailability(for: pending) == .available,
              state.recordings.contains(where: { $0.id == pending.id }) else { return }
        transcribeLectureLocally(pending.id)
    }
}

/// Transcribe Missing: lectures one at a time through the same path as Transcribe Locally.
/// Each transcript is saved as it completes; Stop loses only the one in flight.
@MainActor final class TranscribeMissingRun: ObservableObject {
    enum Status: Equatable {
        case waiting, running, saved, failed(String), stopped
    }
    struct Item: Identifiable, Equatable {
        let id: UUID
        var status: Status
    }

    @Published private(set) var items: [Item]
    @Published private(set) var isRunning = false
    @Published private(set) var finished = false
    private let model: WorkspaceModel
    private var stopRequested = false
    private var current: Task<Void, Error>?

    init(model: WorkspaceModel, recordingIDs: [UUID]) {
        self.model = model
        items = recordingIDs.map { Item(id: $0, status: .waiting) }
    }

    func start() async {
        guard !isRunning, !finished else { return }
        isRunning = true
        defer { isRunning = false; finished = true }
        for index in items.indices {
            let id = items[index].id
            guard !stopRequested else { items[index].status = .stopped; continue }
            items[index].status = .running
            model.markTranscriptionStarted(id)
            let model = model
            let task = Task { @MainActor in try await model.runLectureTranscriber(id, .recording) }
            current = task
            do {
                try await task.value
                if stopRequested { items[index].status = .stopped; model.markTranscriptionFinished(id, failed: false) }
                else { items[index].status = .saved; model.markTranscriptionFinished(id, failed: false) }
            } catch {
                if stopRequested || error is CancellationError {
                    items[index].status = .stopped
                    model.markTranscriptionFinished(id, failed: false)
                } else {
                    items[index].status = .failed(error.localizedDescription)
                    model.markTranscriptionFinished(id, failed: true)
                }
            }
            current = nil
        }
    }

    func stop() {
        stopRequested = true
        current?.cancel()
    }

    func canRetry(_ id: UUID) -> Bool {
        guard !isRunning, let item = items.first(where: { $0.id == id }), case .failed = item.status else { return false }
        return true
    }

    /// Runs one failed lecture again, through the same path.
    func retry(_ id: UUID) async {
        guard canRetry(id), let index = items.firstIndex(where: { $0.id == id }) else { return }
        isRunning = true
        stopRequested = false
        defer { isRunning = false }
        items[index].status = .running
        model.markTranscriptionStarted(id)
        let model = model
        let task = Task { @MainActor in try await model.runLectureTranscriber(id, .recording) }
        current = task
        do {
            try await task.value
            items[index].status = stopRequested ? .stopped : .saved
            model.markTranscriptionFinished(id, failed: false)
        } catch {
            if stopRequested || error is CancellationError {
                items[index].status = .stopped
                model.markTranscriptionFinished(id, failed: false)
            } else {
                items[index].status = .failed(error.localizedDescription)
                model.markTranscriptionFinished(id, failed: true)
            }
        }
        current = nil
    }
}

extension WorkspaceModel {
    /// Measures how much of a lecture would be sent, off the main thread, once per lecture.
    func measureTranscriptionPlan(_ recording: LectureRecording) async {
        guard transcriptionPlans[recording.id] == nil, let path = recording.localAudioPath else { return }
        let url = URL(fileURLWithPath: path)
        let analysis = await Task.detached(priority: .utility) { try? TrailingSilenceDetector.analyze(url: url) }.value
        if let analysis { transcriptionPlans[recording.id] = analysis }
    }

    func startTranscribeMissing(_ recordingIDs: [UUID]) {
        guard transcribeMissingRun?.isRunning != true, !recordingIDs.isEmpty else { return }
        let run = TranscribeMissingRun(model: self, recordingIDs: recordingIDs)
        transcribeMissingRun = run
        Task { @MainActor in await run.start() }
    }
}

/// Transcribe Missing: choose lectures, see what each sends, run one at a time.
struct TranscribeMissingSheet: View {
    @ObservedObject var model: WorkspaceModel
    let classID: UUID
    @ObservedObject var elevenLabs: ElevenLabsCredentials
    @State private var lectures: [LectureRecording] = []
    @State private var selected: Set<UUID> = []
    @State private var showElevenLabs = false

    var body: some View {
        let run = model.transcribeMissingRun
        let course = model.state.classes.first { $0.id == classID }
        let connected = elevenLabs.status?.isConfigured == true || model.elevenLabsConnected
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Transcribe Missing Lectures").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("These lectures in \(course?.shortLabel ?? "this class") have audio but no transcript. LCP sends each to ElevenLabs, one at a time, and leaves out long silence at the end.")
                    .font(.callout).foregroundStyle(WorkspacePalette.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(lectures) { lecture in
                        row(lecture, run: run)
                        Divider()
                    }
                }
                .padding(.horizontal, 20)
            }
            Divider()
            HStack(spacing: 10) {
                if !connected {
                    Label("Connect ElevenLabs to transcribe.", systemImage: "key").font(.callout)
                    Button("Set Up ElevenLabs…") { showElevenLabs = true }
                } else {
                    Text("Total to send: \(totalText)").font(.callout.weight(.medium))
                }
                Spacer()
                if run?.isRunning == true {
                    Button("Stop", role: .destructive) { run?.stop() }
                } else {
                    Button(run?.finished == true ? "Done" : "Cancel") { close() }
                        .keyboardShortcut(.cancelAction)
                    if run?.finished != true {
                        Button("Start") { model.startTranscribeMissing(lectures.filter { selected.contains($0.id) }.map(\.id)) }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.accentProminent).tint(WorkspacePalette.accent)
                            .disabled(!connected || selected.isEmpty)
                    }
                }
            }
            .padding(20)
        }
        .frame(width: 620, height: 520)
        .onAppear {
            if model.transcribeMissingRun?.finished == true { model.transcribeMissingRun = nil }
            lectures = model.transcribeMissingRun?.items.compactMap { item in model.state.recordings.first { $0.id == item.id } }
                ?? model.lecturesMissingTranscripts(classID: classID)
            selected = Set(lectures.map(\.id))
        }
        .task {
            await elevenLabs.refreshStatus()
            for lecture in lectures { await model.measureTranscriptionPlan(lecture) }
        }
        .sheet(isPresented: $showElevenLabs) { ElevenLabsConnectionSheet(credentials: elevenLabs) }
    }

    private var totalText: String {
        let seconds = lectures.filter { selected.contains($0.id) }.compactMap { model.plannedSendDuration($0.id) }.reduce(0, +)
        let measuring = lectures.contains { selected.contains($0.id) && model.transcriptionPlans[$0.id] == nil }
        return LectureRowPresentation.durationText(seconds) + (measuring ? " so far" : "")
    }

    private func close() {
        if model.transcribeMissingRun?.finished == true { model.transcribeMissingRun = nil }
        model.transcribeMissingClassID = nil
    }

    private func row(_ lecture: LectureRecording, run: TranscribeMissingRun?) -> some View {
        let plan = model.transcriptionPlans[lecture.id]
        let status = run?.items.first { $0.id == lecture.id }?.status
        return HStack(alignment: .top, spacing: 12) {
            Toggle(isOn: Binding(get: { selected.contains(lecture.id) },
                                 set: { if $0 { selected.insert(lecture.id) } else { selected.remove(lecture.id) } })) { EmptyView() }
                .toggleStyle(AccentCheckboxStyle())
                .labelsHidden()
                .disabled(run != nil)
                .accessibilityLabel("Transcribe \(LectureRowPresentation.title(for: lecture))")
            VStack(alignment: .leading, spacing: 4) {
                Text(LectureRowPresentation.title(for: lecture)).font(.headline)
                if let plan {
                    Text(model.sendPlanText(lecture.id) ?? "").font(.callout).foregroundStyle(.secondary)
                    if model.longRecordingOffer(lecture.id) == nil, !plan.foundEnd, model.sendLimit(lecture.id) == nil {
                        Text("No clear end of sound found, so the whole recording would be sent.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    SendLimitPicker(model: model, recordingID: lecture.id, disabled: run != nil)
                } else {
                    Text("Measuring…").font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                statusView(status)
                if let run, run.canRetry(lecture.id) {
                    Button("Retry") { Task { @MainActor in await run.retry(lecture.id) } }
                        .controlSize(.small)
                        .accessibilityLabel("Retry \(LectureRowPresentation.title(for: lecture))")
                }
            }
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder private func statusView(_ status: TranscribeMissingRun.Status?) -> some View {
        switch status {
        case .running: HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Transcribing…") }.font(.callout)
        case .saved: Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
        case .failed(let message): Label(message, systemImage: "xmark.octagon").foregroundStyle(.red).font(.caption).frame(maxWidth: 220, alignment: .trailing)
        case .stopped: Text("Stopped").font(.callout).foregroundStyle(.secondary)
        case .waiting: Text("Waiting").font(.callout).foregroundStyle(.secondary)
        case nil: EmptyView()
        }
    }
}

// MARK: Very quiet recordings

/// While recording, a sustained very low level shows a hint (it never stops the recording);
/// the save sheet then warns once more. Detection is `QuietRecordingDetector` in the capture library.
enum QuietRecordingNotice {
    static let hint = "Very quiet — move the Mac closer to the speaker or choose another microphone"
    static let saveWarning = "Very quiet recording; transcripts may be less accurate."
}

extension WorkspaceModel {
    func showsQuietRecordingHint(_ capture: CaptureCoordinator) -> Bool {
        capture.state == .recording && (capture.quietWarning || previewQuietRecording)
    }
}

/// The non-blocking hint shown in the Record bar, the toolbar popover and Recording Options.
struct QuietRecordingHint: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var capture: CaptureCoordinator
    var compact = false

    var body: some View {
        if model.showsQuietRecordingHint(capture) {
            Label(QuietRecordingNotice.hint, systemImage: "speaker.wave.1")
                .font(compact ? .caption : .callout)
                .foregroundStyle(.orange)
                // At most two lines: unbounded wrapping text here made the window's minimum
                // height grow with the narrowest layout and pushed the page out of view.
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Very quiet. Move the Mac closer to the speaker or choose another microphone.")
        }
    }
}

// MARK: Send limit control

/// For a long recording with no clear end: send up to the class's end time, only the first N
/// minutes, or all of it. Shared by Transcribe Missing and the lecture's Transcribe Locally.
struct SendLimitPicker: View {
    @ObservedObject var model: WorkspaceModel
    let recordingID: UUID
    var disabled = false

    var body: some View {
        let offer = model.longRecordingOffer(recordingID)
        let choice = model.sendChoice(recordingID)
        let classEnd = model.classEndTime(recordingID)
        let sendable = model.transcriptionPlans[recordingID]?.sendDuration
        if offer != nil || model.sendChoices[recordingID] != nil, let sendable {
            VStack(alignment: .leading, spacing: 6) {
                if offer != nil {
                    Text("This recording runs far past the class.")
                        .font(.caption).foregroundStyle(.orange)
                }
                HStack(spacing: 8) {
                    Picker("Send", selection: Binding(get: { kind(choice) }, set: { set($0, classEnd: classEnd) })) {
                        if let classEnd {
                            Text("Send up to the class's end time (\(LectureRowPresentation.durationText(classEnd)))").tag(Kind.classEnd)
                        }
                        Text("Send only the first…").tag(Kind.first)
                        Text("Send all of it (\(LectureRowPresentation.durationText(sendable)))").tag(Kind.all)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    if case .firstMinutes(let minutes) = choice {
                        TextField("Minutes", value: Binding(get: { minutes },
                                                             set: { model.setSendChoice(.firstMinutes(min(max(1, $0), Int((sendable / 60).rounded(.up)))), for: recordingID) }),
                                  format: .number)
                            .frame(width: 56)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("Minutes to send")
                        Text("min").font(.callout).foregroundStyle(.secondary)
                    }
                }
                .disabled(disabled)
            }
        } else if sendable != nil {
            // Any lecture can be capped by hand.
            Menu("Send…") {
                if let classEnd {
                    Button("Up to the class's end time (\(LectureRowPresentation.durationText(classEnd)))") { set(.classEnd, classEnd: classEnd) }
                }
                Button("Only the first…") { set(.first, classEnd: classEnd) }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .font(.callout)
            .disabled(disabled)
            .help("Send only part of this recording")
        }
    }

    private enum Kind: Hashable { case classEnd, first, all }

    private func kind(_ choice: SendLimitChoice) -> Kind {
        switch choice {
        case .classEnd: .classEnd
        case .firstMinutes: .first
        case .all: .all
        }
    }

    private func set(_ kind: Kind, classEnd: TimeInterval?) {
        switch kind {
        case .classEnd: model.setSendChoice(.classEnd, for: recordingID)
        case .first:
            let minutes = Int(((classEnd ?? Double(LongRecordingOffer.defaultManualMinutes) * 60) / 60).rounded())
            model.setSendChoice(.firstMinutes(minutes), for: recordingID)
        case .all: model.setSendChoice(.all, for: recordingID)
        }
    }
}

/// A checkbox in LCP's accent. The system checkbox ignores the tint and turns grey in inactive
/// windows; this one keeps the Toggle's behavior and accessibility.
struct AccentCheckboxStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(configuration.isOn ? AnyShapeStyle(RecordingColors.checkbox) : AnyShapeStyle(Color.clear))
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(configuration.isOn ? RecordingColors.checkbox : Color.secondary.opacity(0.6), lineWidth: 1)
                    if configuration.isOn {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(WorkspacePalette.onAccent)
                    }
                }
                .frame(width: 16, height: 16)
                .opacity(isEnabled ? 1 : 0.5)
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
