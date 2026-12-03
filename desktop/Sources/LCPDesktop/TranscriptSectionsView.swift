import SwiftUI
import LCPContextCore
import LCPContextServices

/// "Refine Transcript Sections…": splits transcripts saved as one whole-recording passage into
/// sentence sections with approximate times, using only the recordings on this Mac.
@MainActor final class TranscriptRefineRun: ObservableObject {
    /// A transcript that can't be placed (or whose audio changed) is skipped with a reason; the
    /// run goes on to the next one.
    enum Status: Equatable { case waiting, running, refined(Int), unchanged, skipped(String) }
    struct Item: Identifiable, Equatable { let id: UUID; var status: Status }

    @Published private(set) var items: [Item]
    @Published private(set) var isRunning = false
    @Published private(set) var finished = false
    private let model: WorkspaceModel

    init(model: WorkspaceModel, recordingIDs: [UUID]) {
        self.model = model
        items = recordingIDs.map { Item(id: $0, status: .waiting) }
    }

    func start() async {
        guard !isRunning, !finished, let repository = model.repository else { return }
        isRunning = true
        defer { isRunning = false; finished = true }
        let refinement = TranscriptRefinement(library: model.rootURL, repository: repository)
        for index in items.indices {
            items[index].status = .running
            guard let plan = refinement.plan(items[index].id) else { items[index].status = .unchanged; continue }
            do {
                // Reading the audio happens off the main thread; saving is one library edit.
                let sections = try await Task.detached(priority: .userInitiated) { try TranscriptRefinement.sections(for: plan) }.value
                switch try refinement.commit(plan, sections: sections) {
                case .refined(let count): items[index].status = .refined(count)
                case .unchanged: items[index].status = .unchanged
                }
            } catch {
                let reason = error.localizedDescription
                items[index].status = .skipped(reason.hasPrefix("Skipped") ? reason : "Skipped: \(reason)")
            }
        }
        // Each commit saved through `update`; a skipped item saved nothing.
        model.adoptRepositoryState()
    }
}

enum TranscriptRefineScope: Identifiable, Equatable {
    case all
    case lecture(UUID)
    var id: String { switch self { case .all: "all"; case .lecture(let id): id.uuidString } }
}

extension WorkspaceModel {
    /// Lectures whose transcript is one whole-recording passage and whose audio is on this Mac.
    var refinableTranscripts: [LectureRecording] {
        guard let repository else { return [] }
        return sortedLectures(TranscriptRefinement(library: rootURL, repository: repository).candidates())
    }

    func canRefineSections(_ recordingID: UUID) -> Bool { refinableTranscripts.contains { $0.id == recordingID } }

    /// How many qualifying transcripts were refined before by an older alignment version.
    var reRefinableTranscriptCount: Int {
        guard let repository else { return 0 }
        let refinement = TranscriptRefinement(library: rootURL, repository: repository)
        return refinement.candidates().filter { refinement.plan($0.id)?.isReRefine == true }.count
    }
}

/// What the lecture detail says about where its section times came from.
enum TranscriptTimingNote {
    static func text(for revision: TranscriptRevision) -> String? {
        if revision.timingSource == "approximate" { return "Section times are approximate" }
        if revision.usesRecordingTiming == true { return "Whole-recording transcript · Word timing unavailable" }
        return nil
    }
}

struct TranscriptRefineSheet: View {
    @ObservedObject var model: WorkspaceModel
    let scope: TranscriptRefineScope
    let close: () -> Void
    @State private var lectures: [LectureRecording] = []
    @State private var reRefine = 0

    static func qualifyText(total: Int, reRefine: Int) -> String {
        let base = total == 1 ? "1 transcript qualifies" : "\(total) transcripts qualify"
        return reRefine > 0 ? "\(base) (\(reRefine) to re-refine)" : base
    }
    @StateObject private var holder = RunHolder()

    @MainActor final class RunHolder: ObservableObject { @Published var run: TranscriptRefineRun? }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Refine Transcript Sections").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("These transcripts are one long passage without timing, or were split by an earlier version of LCP. LCP finds where each recording has speech and splits the text into sentences across it. Everything happens on this Mac; nothing is sent anywhere. Section times are approximate, and the original transcript stays in the library, so existing citations still work.")
                    .font(.callout).foregroundStyle(WorkspacePalette.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider()
            if lectures.isEmpty {
                ContentUnavailableView("Nothing to Refine", systemImage: "text.badge.checkmark",
                                       description: Text("Every transcript with audio on this Mac already has sections."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(lectures) { lecture in
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(LectureRowPresentation.title(for: lecture)).font(.headline)
                                    Text(model.state.classes.first { $0.id == lecture.classID }?.displayLabel ?? "No class")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                Spacer()
                                status(holder.run?.items.first { $0.id == lecture.id }?.status)
                            }
                            .padding(.vertical, 10)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            Divider()
            HStack {
                Text(Self.qualifyText(total: lectures.count, reRefine: reRefine))
                    .font(.callout.weight(.medium))
                Spacer()
                if holder.run?.finished == true {
                    Button("Done", action: close).keyboardShortcut(.defaultAction).buttonStyle(.accentProminent)
                } else {
                    Button("Cancel", action: close).keyboardShortcut(.cancelAction).disabled(holder.run?.isRunning == true)
                    Button("Refine") {
                        let run = TranscriptRefineRun(model: model, recordingIDs: lectures.map(\.id))
                        holder.run = run
                        Task { @MainActor in await run.start() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.accentProminent).tint(WorkspacePalette.accent)
                    .disabled(lectures.isEmpty || holder.run != nil)
                }
            }
            .padding(20)
        }
        .frame(width: 560, height: 460)
        .onAppear {
            let all = model.refinableTranscripts
            switch scope {
            case .all: lectures = all
            case .lecture(let id): lectures = all.filter { $0.id == id }
            }
            if let repository = model.repository {
                let refinement = TranscriptRefinement(library: model.rootURL, repository: repository)
                reRefine = lectures.filter { refinement.plan($0.id)?.isReRefine == true }.count
            }
        }
    }

    @ViewBuilder private func status(_ status: TranscriptRefineRun.Status?) -> some View {
        switch status {
        case .running: ProgressView().controlSize(.small)
        case .refined(let count): Label("\(count) sections", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
        case .unchanged: Text("Already refined").font(.callout).foregroundStyle(.secondary)
        case .skipped(let reason): Label(reason, systemImage: "forward.end").foregroundStyle(.orange).font(.caption).frame(maxWidth: 240, alignment: .trailing)
        case .waiting: Text("Waiting").font(.callout).foregroundStyle(.secondary)
        case nil: EmptyView()
        }
    }
}
