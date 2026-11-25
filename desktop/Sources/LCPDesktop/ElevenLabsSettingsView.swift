import SwiftUI

struct ElevenLabsSettingsView: View {
    @ObservedObject var credentials: ElevenLabsCredentials
    @State private var apiKey = ""
    @State private var errorMessage: String?
    @State private var request: Task<Void, Never>?

    private var hasKey: Bool { credentials.status?.isConfigured == true }

    var body: some View {
        Form {
            Section("ElevenLabs connection") {
                LabeledContent("Status", value: credentials.status?.label ?? "Reading status…")
                if case let .verified(date) = credentials.status {
                    LabeledContent("Account checked", value: date.formatted(date: .abbreviated, time: .shortened))
                }
                if credentials.status == .unavailable {
                    Text("Unlock your Mac Keychain to manage this key.")
                    Button("Try Again") { run { await credentials.refreshStatus() } }
                } else {
                    if hasKey {
                        HStack {
                            Button("Check Connection") { run { try await credentials.checkSavedKey() } }
                            Button("Disconnect", role: .destructive) {
                                run {
                                    try await credentials.removeAsync()
                                    apiKey = ""
                                }
                            }
                        }
                    }
                    SecureField(hasKey ? "Replacement API key" : "ElevenLabs API key", text: $apiKey)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(hasKey ? "Replacement ElevenLabs API key" : "ElevenLabs API key")
                    HStack {
                        Button(hasKey ? "Replace and Test Key" : "Test and Save Key") {
                            let candidate = apiKey
                            run {
                                try await credentials.checkAndSave(candidate)
                                apiKey = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Link("Get an API Key", destination: URL(string: "https://elevenlabs.io/app/developers/api-keys")!)
                    }
                    Text("Enable Speech to Text on your key. LCP keeps it in the Mac Keychain for this library. Testing the connection sends no lecture audio.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .disabled(credentials.activity != nil || credentials.status == nil)
            if let activity = credentials.activity {
                ProgressView(activity).controlSize(.small)
            } else if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            Section("Transcribe a lecture") {
                Text("In a class, open Lectures, select a recording and choose Transcribe Locally. ElevenLabs processes that audio using your account and may charge for it. LCP saves the transcript in this library for offline use.")
            }
        }
        .formStyle(.grouped)
        .task { await credentials.refreshStatus() }
        .onDisappear { request?.cancel(); request = nil; apiKey = ""; errorMessage = nil }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard request == nil else { return }
        errorMessage = nil
        request = Task { @MainActor in
            do { try await action() }
            catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
            if !Task.isCancelled { request = nil }
        }
    }
}

struct ElevenLabsConnectionSheet: View {
    let credentials: ElevenLabsCredentials
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("ElevenLabs", systemImage: "waveform.and.mic")
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            ElevenLabsSettingsView(credentials: credentials)
        }
        .frame(width: 500, height: 435)
        .tint(WorkspacePalette.accent)
    }
}
