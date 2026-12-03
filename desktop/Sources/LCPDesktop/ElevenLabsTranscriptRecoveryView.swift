import LCPContextCore
import LCPContextServices
import SwiftUI
import UniformTypeIdentifiers

struct ElevenLabsTranscriptRecoveryView: View {
    let recording: LectureRecording
    let hasKey: Bool
    let recover: (LectureTranscriptSource) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var transcriptionID = ""
    @State private var choosingFile = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Recover an ElevenLabs transcript").font(.title2.bold())
            Text("Choose the result for \(recording.filename). LCP attaches it to this lecture without submitting audio again.")
                .foregroundStyle(.secondary)
            if hasKey {
                TextField("ElevenLabs transcription ID", text: $transcriptionID)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Button("Import JSON…") { choosingFile = true }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if hasKey {
                    Button("Retrieve Transcript") { finish(.transcriptionID(transcriptionID)) }
                        .keyboardShortcut(.defaultAction).buttonStyle(.accentProminent)
                        .disabled(transcriptionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(24).frame(width: 480)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result { finish(.jsonFile(url)) }
        }
    }

    private func finish(_ source: LectureTranscriptSource) {
        dismiss()
        recover(source)
    }
}
